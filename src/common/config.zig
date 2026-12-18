//! Parser for `dklilo.conf`, which follows LILO's syntax: `key = value`, one
//! per line, `#` starts a comment, values may be double-quoted, and `image` or
//! `other` starts a new boot entry that the following keys belong to.
//! See SPEC.md section 5.2 for the keys.
//!
//! Strings in the result point into the input text (nothing is copied), so the
//! input must outlive the `Config`.

const std = @import("std");
const password = @import("password.zig");

pub const Error = error{
    /// A line that isn't `key = value`, a bad number, or a bad quote.
    Syntax,
    UnknownKey,
    /// An entry-only key before any `image`/`other`, or a key that does not
    /// apply to this kind of entry.
    MisplacedKey,
    DuplicateLabel,
    /// `default` names a label that doesn't exist.
    UnknownDefault,
    /// An entry with no `image`/`other` value or an empty label.
    MissingValue,
    OutOfMemory,
};

pub const Diagnostic = struct {
    /// 1-based line number of the problem (0 when it isn't about one line).
    line: usize = 0,
    /// Things that are accepted but probably not meant, for `dklilo check`:
    /// the loader ignores them, so that they never stop a boot.
    warnings: [8]Warning = undefined,
    warning_count: usize = 0,

    /// LILO keys that were accepted and have no effect, for `dklilo check`,
    /// each named once.
    ignored: [32]Ignored = undefined,
    ignored_count: usize = 0,

    pub const Ignored = struct {
        key: []const u8,
        kind: enum {
            /// LILO's installer: not needed.
            installer,
            /// Needs something dklilo doesn't do (writing to the disk, or
            /// telling a real PC from a virtual one).
            unsupported,
            /// Kept for the graphics menu, which doesn't exist yet.
            reserved,
        },
    };

    pub const Warning = struct { line: usize, key: []const u8, kind: enum { repeated, ignored_value, root_current } };

    fn warn(self: ?*Diagnostic, w: Warning) void {
        const d = self orelse return;
        if (d.warning_count == d.warnings.len) return;
        d.warnings[d.warning_count] = w;
        d.warning_count += 1;
    }

    fn noteIgnored(self: ?*Diagnostic, key: []const u8, kind: @FieldType(Ignored, "kind")) void {
        const d = self orelse return;
        for (d.ignoredSlice()) |i| if (std.mem.eql(u8, i.key, key)) return;
        if (d.ignored_count == d.ignored.len) return;
        d.ignored[d.ignored_count] = .{ .key = key, .kind = kind };
        d.ignored_count += 1;
    }

    pub fn ignoredSlice(self: *const Diagnostic) []const Ignored {
        return self.ignored[0..self.ignored_count];
    }

    pub fn warningSlice(self: *const Diagnostic) []const Warning {
        return self.warnings[0..self.warning_count];
    }
};

pub const max_maps = 4;

/// `bls` entries are replaced by `linux` ones (`bls.expand`) before the menu.
pub const EntryKind = enum { linux, chain, bls };

/// What an entry asks of the password: LILO's `bypass` (and `restricted = no`)
/// is `open`; `restricted` asks for it only to change the command line;
/// `mandatory` also asks to boot.
pub const Access = enum { unset, open, restricted, mandatory };

pub const Serial = struct { port: u8, baud: u32 };

pub const Entry = struct {
    kind: EntryKind,
    /// `image` path for Linux, the `other` target for chainload entries.
    target: []const u8,
    label: []const u8,
    root: ?[]const u8 = null,
    append: ?[]const u8 = null,
    initrds: []const []const u8 = &.{},
    subvol: ?[]const u8 = null,
    /// `iso =`: an ISO file (on the entry's volume) that `image` and `initrd`
    /// are read from. The kernel is told where the file is.
    iso: ?[]const u8 = null,
    /// Derived from `access` when the file has been read: the password guards
    /// editing the command line.
    restricted: bool = false,
    /// The password guards booting the entry at all.
    mandatory: bool = false,
    access: Access = .unset,
    /// The entry's own password hash; else the global one counts.
    password: ?[]const u8 = null,
    /// `alias=`: a second name `default` may use, and `single-key` ignores.
    alias: ?[]const u8 = null,
    /// `optional`: `dklilo check` only warns when its files are missing.
    optional: bool = false,
    /// `boot-as` / `master-boot` (chainload entries).
    drive: DriveRule = .none,
    /// `map-drive = A` with `to = B`: BIOS calls for drive A go to drive B.
    maps: [max_maps][2]u8 = undefined,
    map_count: u8 = 0,
    /// `read-only` (true) or `read-write` (false): passed as `ro` or `rw`.
    read_only: ?bool = null,
    /// `vga=`: `normal`, `ext`, `ask` or a number, passed as `vga=`.
    vga: ?[]const u8 = null,
    /// `ramdisk=`: the size of the RAM disk in KiB, passed as `ramdisk_size=`
    /// (0: none).
    ramdisk_kib: ?u32 = null,
    /// `addappend=`: added after `append`.
    addappend: ?[]const u8 = null,
    /// `literal=`: the whole command line, instead of `root=`, `append` and
    /// the rest.
    literal: ?[]const u8 = null,
    /// Line of the `image`/`other` that started the entry, for diagnostics.
    line: usize = 0,
};

/// How an `other =` entry renumbers the BIOS drive it boots: `boot-as = N`
/// gives the drive code N; `master-boot` gives 0x80 (0 for a floppy).
pub const DriveRule = union(enum) { none, boot_as: u8, master };

pub const Defaults = struct {
    drive: DriveRule = .none,
    root: ?[]const u8 = null,
    append: ?[]const u8 = null,
    addappend: ?[]const u8 = null,
    read_only: ?bool = null,
    vga: ?[]const u8 = null,
    ramdisk_kib: ?u32 = null,
    access: Access = .unset,
    optional: bool = false,
};

/// `menu-scheme`: VGA attribute bytes (foreground in the low four bits,
/// background in bits 4 to 6) for the menu's text, the selected entry, the
/// border (which dklilo doesn't draw yet) and the title.
pub const Scheme = struct { text: u8, highlight: u8, border: u8, title: u8 };

/// `bmp-colors`: palette indexes of the picture for the entries, normal and
/// selected; null is "not given" (transparent background, no shadow).
pub const BmpColors = struct {
    fg: ?u8 = null,
    bg: ?u8 = null,
    sh: ?u8 = null,
    hfg: ?u8 = null,
    hbg: ?u8 = null,
    hsh: ?u8 = null,
};

/// `bmp-table`: where the entries go, in pixels of the 640x480 picture.
pub const BmpTable = struct {
    x: u16,
    y: u16,
    cols: u8 = 1,
    /// Entries in a column before the next one starts.
    rows: u8 = 10,
    /// Distance between the left edges of two columns.
    xsep: u16 = 160,
};

/// `bmp-timer`: where the countdown goes, and its colours (palette indexes).
pub const BmpTimer = struct { x: u16, y: u16, fg: ?u8 = null, bg: ?u8 = null, sh: ?u8 = null };

pub const Resolution = struct { width: u32, height: u32 };

pub const Config = struct {
    allocator: std.mem.Allocator,
    /// Tenths of a second; null waits forever.
    timeout: ?u32 = null,
    default: ?[]const u8 = null,
    prompt: bool = false,
    /// `boot`: where LILO installs; `install-bios --config` uses it when no
    /// disk is given.
    boot: ?[]const u8 = null,
    /// `unattended`: typed (or noise) characters restart the countdown instead
    /// of stopping it.
    unattended: bool = false,
    /// `nowarn`: `dklilo check` and the installer leave out their warnings.
    nowarn: bool = false,
    /// `single-key`: a key that is the first letter of exactly one label
    /// boots that entry.
    single_key: bool = false,
    serial: ?Serial = null,
    /// The password's hash, in either form `password.zig` describes.
    password: ?[]const u8 = null,
    /// `resolution = WxH`: the graphics mode the UEFI loader asks for. Null
    /// leaves the firmware's choice alone.
    resolution: ?Resolution = null,
    /// `menu-title`: replaces "dklilo boot menu".
    menu_title: ?[]const u8 = null,
    menu_scheme: ?Scheme = null,
    /// `bitmap`: a 640x480 BMP behind the menu (UEFI), with `bmp-colors`,
    /// `bmp-table` and `bmp-timer` (`none`: no countdown).
    bitmap: ?[]const u8 = null,
    bmp_colors: ?BmpColors = null,
    bmp_table: ?BmpTable = null,
    bmp_timer: ?BmpTimer = null,
    bmp_timer_none: bool = false,
    /// `message`: a text file (a path as `image` takes) shown above the menu.
    message: ?[]const u8 = null,
    /// What an entry that doesn't say otherwise gets (`root`, `append`,
    /// `addappend`, `read-only`/`read-write`, `ramdisk` and `vga` before the
    /// first entry). The parser has already copied them into the entries.
    defaults: Defaults = .{},
    entries: []Entry = &.{},
    /// Text built from lines joined by a trailing backslash.
    owned: []const []u8 = &.{},

    pub fn deinit(self: *Config) void {
        for (self.owned) |o| self.allocator.free(o);
        self.allocator.free(self.owned);
        for (self.entries) |e| self.allocator.free(e.initrds);
        self.allocator.free(self.entries);
        self.* = undefined;
    }

    /// Index of the entry to boot by default: `default`, else the first.
    pub fn defaultIndex(self: *const Config) usize {
        if (self.default) |d| return self.find(d) orelse 0;
        return 0;
    }

    /// Whether some password could match `password`. The parser checks only
    /// which form it is: a loader that rejected the file would drop to the
    /// manual prompt with no password at all, whereas a value nothing matches
    /// keeps everything it guards locked. `dklilo check` reports it.
    pub fn passwordUsable(self: *const Config) bool {
        if (self.password) |p| if (!password.isUsable(p)) return false;
        for (self.entries) |e| if (e.password) |p| if (!password.isUsable(p)) return false;
        return true;
    }

    pub fn find(self: *const Config, label: []const u8) ?usize {
        for (self.entries, 0..) |e, i| {
            if (std.mem.eql(u8, e.label, label)) return i;
            if (e.alias) |a| if (std.mem.eql(u8, a, label)) return i;
        }
        return null;
    }
};

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r");
}

/// Removes a comment and surrounding quotes. A `#` inside quotes is text.
fn cleanValue(raw: []const u8) Error![]const u8 {
    var in_quote = false;
    var end = raw.len;
    for (raw, 0..) |c, i| {
        if (c == '"') in_quote = !in_quote;
        if (c == '#' and !in_quote) {
            end = i;
            break;
        }
    }
    if (in_quote) return error.Syntax;
    const v = trim(raw[0..end]);
    if (v.len >= 2 and v[0] == '"' and v[v.len - 1] == '"') return v[1 .. v.len - 1];
    if (std.mem.indexOfScalar(u8, v, '"') != null) return error.Syntax;
    return v;
}

/// A BIOS drive code: decimal, or hexadecimal with `0x`.
fn parseNum8(s: []const u8) Error!u8 {
    return std.fmt.parseInt(u8, s, 0) catch error.Syntax;
}

/// A colour index of `bmp-colors`; empty is "not given".
fn bmpIndex(s: []const u8) Error!?u8 {
    const t = trim(s);
    if (t.len == 0) return null;
    return std.fmt.parseInt(u8, t, 10) catch error.Syntax;
}

/// `bmp-colors = fg,bg,sh,hfg,hbg,hsh`: up to six, any may be empty.
fn parseBmpColors(value: []const u8) Error!BmpColors {
    var out = BmpColors{};
    var it = std.mem.splitScalar(u8, value, ',');
    var n: usize = 0;
    while (it.next()) |part| : (n += 1) {
        const v = try bmpIndex(part);
        switch (n) {
            0 => out.fg = v,
            1 => out.bg = v,
            2 => out.sh = v,
            3 => out.hfg = v,
            4 => out.hbg = v,
            5 => out.hsh = v,
            else => return error.Syntax,
        }
    }
    return out;
}

/// A position of `bmp-table` and `bmp-timer` as pixels: character cells
/// counted from 1 (`cell` pixels wide), or pixels with a `p` suffix.
fn bmpCoord(s: []const u8, cell: u16) Error!u16 {
    var t = trim(s);
    const pixels = t.len > 0 and (t[t.len - 1] == 'p' or t[t.len - 1] == 'P');
    if (pixels) t = trim(t[0 .. t.len - 1]);
    const n = std.fmt.parseInt(u16, t, 10) catch return error.Syntax;
    if (pixels) return if (n < 640) n else error.Syntax;
    if (n < 1 or n > 80) return error.Syntax;
    return (n - 1) * cell;
}

/// `bmp-table = x,y,ncol,nrow,xsep,spill`. Only `x` and `y` are needed.
fn parseBmpTable(value: []const u8) Error!BmpTable {
    var it = std.mem.splitScalar(u8, value, ',');
    var out = BmpTable{ .x = 0, .y = 0 };
    var n: usize = 0;
    var spill: ?u8 = null;
    while (it.next()) |part| : (n += 1) {
        switch (n) {
            0 => out.x = try bmpCoord(part, 8),
            1 => out.y = try bmpCoord(part, 16),
            2 => out.cols = std.fmt.parseInt(u8, trim(part), 10) catch return error.Syntax,
            3 => out.rows = std.fmt.parseInt(u8, trim(part), 10) catch return error.Syntax,
            4 => out.xsep = try bmpCoord(part, 8) + if (part.len > 0 and (part[part.len - 1] == 'p' or part[part.len - 1] == 'P')) @as(u16, 0) else 8,
            5 => spill = std.fmt.parseInt(u8, trim(part), 10) catch return error.Syntax,
            else => return error.Syntax,
        }
    }
    if (n < 2 or out.cols < 1 or out.cols > 5 or out.rows < 1) return error.Syntax;
    // LILO's `spill` is how many entries fill a column before the next one;
    // a column holds at most `rows`.
    if (spill) |sp| out.rows = @min(out.rows, @max(sp, 1));
    return out;
}

/// `bmp-timer = x,y,fg,bg,sh`.
fn parseBmpTimer(value: []const u8) Error!BmpTimer {
    var it = std.mem.splitScalar(u8, value, ',');
    var out = BmpTimer{ .x = 0, .y = 0 };
    var n: usize = 0;
    while (it.next()) |part| : (n += 1) {
        switch (n) {
            0 => out.x = try bmpCoord(part, 8),
            1 => out.y = try bmpCoord(part, 16),
            2 => out.fg = try bmpIndex(part),
            3 => out.bg = try bmpIndex(part),
            4 => out.sh = try bmpIndex(part),
            else => return error.Syntax,
        }
    }
    if (n < 2) return error.Syntax;
    return out;
}

fn parseNum(comptime T: type, s: []const u8) Error!T {
    return std.fmt.parseInt(T, s, 10) catch error.Syntax;
}

/// Whether a flag written as `key` or `key = value` is on: it is, unless the
/// value says no. (It used to be on whatever the value said.)
fn flag(diag: ?*Diagnostic, line: usize, key: []const u8, value: []const u8) bool {
    for ([_][]const u8{ "no", "false", "off", "0" }) |no| {
        if (std.ascii.eqlIgnoreCase(value, no)) return false;
    }
    const known = value.len == 0 or for ([_][]const u8{ "yes", "true", "on", "1" }) |yes| {
        if (std.ascii.eqlIgnoreCase(value, yes)) break true;
    } else false;
    if (!known) Diagnostic.warn(diag, .{ .line = line, .key = key, .kind = .ignored_value });
    return true;
}

/// LILO keys that describe how LILO installs itself (its map file, the boot
/// sector and BIOS disk geometry, RAID and device handling). dklilo reads
/// filesystems itself and has no use for them, so they are accepted, with or
/// without a value, anywhere in the file, and do nothing.
pub const lilo_ignored = [_][]const u8{
    "map",                          "backup",                 "force-backup",
    "compact",                      "install",                "fix-table",
    "ignore-table",                 "change-rules",           "lba32",
    "linear",                       "geometric",              "disk",
    "disktab",                      "bios-passes-dl",         "large-memory",
    "static-BIOS-codes",            "suppress-boot-time-BIOS-data",
    "noraid",                       "raid-extra-boot",        "nodevcache",
    "el-torito-bootable-CD", "verbose",
    // `other =`: LILO's own chain loader file and a partition table to pass on.
    // dklilo's chain loader hands over the partition entry itself.
    "loader", "table", "unsafe",
};

/// LILO keys for things dklilo doesn't do: `lock` and `fallback` store a
/// command line on the disk (dklilo never writes to it); the others depend on
/// telling a PC with a keyboard from a headless one, or a real machine from
/// VMware. Accepted, with or without a value, and do nothing.
pub const lilo_unsupported = [_][]const u8{
    "lock", "fallback", "nokbdefault", "nokbdisable", "vmdefault", "vmwarn", "vmdisable",
    // `change`, with the rules under it, rewrites partition tables.
    "change", "automatic", "partition", "set", "activate", "deactivate",
};

/// `bmp-retain` keeps the picture for the kernel, which a UEFI loader cannot
/// promise: accepted and without effect.
pub const lilo_reserved = [_][]const u8{"bmp-retain"};

fn inList(list: []const []const u8, key: []const u8) bool {
    for (list) |k| if (std.mem.eql(u8, k, key)) return true;
    return false;
}

/// Keys that may be given once, globally or once per entry.
const single_keys = [_][]const u8{ "timeout", "delay", "default", "boot", "password", "serial", "resolution", "menu-title", "menu-scheme", "message", "bitmap", "bmp-colors", "bmp-table", "bmp-timer", "label", "alias", "boot-as", "root", "append", "addappend", "literal", "vga", "ramdisk", "subvol", "iso" };

/// Whether a line is continued on the next one: it ends in a backslash and is
/// not a comment.
fn continues(raw: []const u8) bool {
    const t = trim(raw);
    return t.len > 0 and t[0] != '#' and t[t.len - 1] == '\\';
}

/// Parses `text`. On error, `diag` (if given) gets the offending line.
pub fn parse(allocator: std.mem.Allocator, text: []const u8, diag: ?*Diagnostic) Error!Config {
    var cfg = Config{ .allocator = allocator };
    errdefer cfg.deinit();

    var entries: std.ArrayList(Entry) = .empty;
    errdefer {
        for (entries.items) |e| allocator.free(e.initrds);
        entries.deinit(allocator);
    }
    var initrds: std.ArrayList([]const u8) = .empty;
    defer initrds.deinit(allocator);

    var owned: std.ArrayList([]u8) = .empty;
    errdefer {
        for (owned.items) |o| allocator.free(o);
        owned.deinit(allocator);
    }
    var delay: ?u32 = null;
    var pending_map: ?u8 = null; // a `map-drive` still waiting for its `to`
    var pending_line: usize = 0;

    var seen: u32 = 0; // `single_keys` already given in this part of the file
    var line_no: usize = 0;
    const body = if (std.mem.startsWith(u8, text, "\xEF\xBB\xBF")) text[3..] else text;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |first_raw| {
        line_no += 1;
        const first_line = line_no;
        errdefer if (diag) |d| {
            d.line = first_line;
        };
        var line_raw = first_raw;
        // A backslash at the end of a line joins it to the next one.
        if (continues(first_raw)) {
            var joined: std.ArrayList(u8) = .empty;
            errdefer joined.deinit(allocator);
            var cur = first_raw;
            var first = true;
            while (true) {
                const t = trim(cur);
                const more = t.len > 0 and t[t.len - 1] == '\\';
                const piece = if (more) t[0 .. t.len - 1] else t;
                try joined.appendSlice(allocator, if (first) piece else std.mem.trimStart(u8, piece, " \t"));
                first = false;
                if (!more) break;
                cur = lines.next() orelse break;
                line_no += 1;
            }
            const text_owned = try joined.toOwnedSlice(allocator);
            errdefer allocator.free(text_owned);
            try owned.append(allocator, text_owned);
            line_raw = text_owned;
        }
        const line = trim(line_raw);
        if (line.len == 0 or line[0] == '#') continue;

        const eq = std.mem.indexOfScalar(u8, line, '=');
        const key = trim(if (eq) |i| line[0..i] else line);
        const value = if (eq) |i| try cleanValue(line[i + 1 ..]) else "";
        const has_value = eq != null;

        // Flags need no value.
        if (std.mem.eql(u8, key, "prompt")) {
            cfg.prompt = flag(diag, line_no, key, value);
            continue;
        }
        if (std.mem.eql(u8, key, "unattended") or std.mem.eql(u8, key, "nowarn")) {
            if (entries.items.len != 0) return error.MisplacedKey;
            const on = flag(diag, line_no, key, value);
            if (key[0] == 'u') cfg.unattended = on else cfg.nowarn = on;
            continue;
        }
        if (std.mem.eql(u8, key, "master-boot")) {
            const rule: DriveRule = if (flag(diag, line_no, key, value)) .master else .none;
            if (entries.items.len == 0) {
                cfg.defaults.drive = rule;
            } else {
                const e = &entries.items[entries.items.len - 1];
                if (e.kind != .chain) return error.MisplacedKey;
                e.drive = rule;
            }
            continue;
        }
        if (std.mem.eql(u8, key, "single-key")) {
            if (entries.items.len != 0) return error.MisplacedKey;
            cfg.single_key = flag(diag, line_no, key, value);
            continue;
        }
        if (std.mem.eql(u8, key, "optional")) {
            const on = flag(diag, line_no, key, value);
            if (entries.items.len == 0) cfg.defaults.optional = on else entries.items[entries.items.len - 1].optional = on;
            continue;
        }
        if (std.mem.eql(u8, key, "restricted") or std.mem.eql(u8, key, "mandatory") or std.mem.eql(u8, key, "bypass")) {
            const on = flag(diag, line_no, key, value);
            const a: Access = if (!on or key[0] == 'b') .open else if (key[0] == 'r') .restricted else .mandatory;
            if (entries.items.len == 0) {
                if (key[0] == 'b') return error.MisplacedKey;
                cfg.defaults.access = a;
            } else {
                entries.items[entries.items.len - 1].access = a;
            }
            continue;
        }
        if (std.mem.eql(u8, key, "read-only") or std.mem.eql(u8, key, "read-write")) {
            const on = flag(diag, line_no, key, value);
            const v: ?bool = if (!on) null else std.mem.eql(u8, key, "read-only");
            if (entries.items.len == 0) {
                cfg.defaults.read_only = v;
            } else {
                const e = &entries.items[entries.items.len - 1];
                if (e.kind != .linux) return error.MisplacedKey;
                e.read_only = v;
            }
            continue;
        }
        if (inList(&lilo_ignored, key)) {
            Diagnostic.noteIgnored(diag, key, .installer);
            continue;
        }
        if (inList(&lilo_unsupported, key)) {
            Diagnostic.noteIgnored(diag, key, .unsupported);
            continue;
        }
        if (inList(&lilo_reserved, key)) {
            Diagnostic.noteIgnored(diag, key, .reserved);
            continue;
        }
        if (!has_value) return error.Syntax;

        for (single_keys, 0..) |name, bit| {
            if (!std.mem.eql(u8, key, name)) continue;
            const mask = @as(u32, 1) << @intCast(bit);
            if (seen & mask != 0) Diagnostic.warn(diag, .{ .line = line_no, .key = key, .kind = .repeated });
            seen |= mask;
        }

        if (std.mem.eql(u8, key, "image") or std.mem.eql(u8, key, "other") or std.mem.eql(u8, key, "bls")) {
            if (value.len == 0) return error.MissingValue;
            if (pending_map != null) {
                if (diag) |d| d.line = pending_line;
                return error.MissingValue;
            }
            try finishEntry(allocator, &entries, &initrds);
            const kind: EntryKind = switch (key[0]) {
                'i' => .linux,
                'o' => .chain,
                else => .bls,
            };
            try entries.append(allocator, .{
                .kind = kind,
                .target = value,
                .label = switch (kind) {
                    .linux => std.fs.path.basename(value),
                    .chain => value,
                    .bls => "linux",
                },
                .line = line_no,
            });
            seen = 0;
            continue;
        }

        if (entries.items.len == 0) {
            // Global keys.
            if (std.mem.eql(u8, key, "timeout")) {
                cfg.timeout = try parseNum(u32, value);
            } else if (std.mem.eql(u8, key, "default")) {
                cfg.default = value;
            } else if (std.mem.eql(u8, key, "password")) {
                if (value.len != 64 and !std.mem.startsWith(u8, value, password.prefix)) return error.Syntax;
                cfg.password = value;
            } else if (std.mem.eql(u8, key, "serial")) {
                var it = std.mem.splitScalar(u8, value, ',');
                const port = try parseNum(u8, trim(it.next().?));
                const baud = if (it.next()) |b| try parseNum(u32, trim(b)) else 9600;
                if (it.next() != null) Diagnostic.warn(diag, .{ .line = line_no, .key = key, .kind = .ignored_value });
                if (baud == 0 or baud > 115200) return error.Syntax;
                cfg.serial = .{ .port = port, .baud = baud };
            } else if (std.mem.eql(u8, key, "boot-as")) {
                cfg.defaults.drive = .{ .boot_as = try parseNum8(value) };
            } else if (std.mem.eql(u8, key, "boot")) {
                if (value.len == 0) return error.MissingValue;
                cfg.boot = value;
            } else if (std.mem.eql(u8, key, "menu-title")) {
                cfg.menu_title = value;
            } else if (std.mem.eql(u8, key, "menu-scheme")) {
                cfg.menu_scheme = try parseScheme(value);
            } else if (std.mem.eql(u8, key, "bitmap")) {
                if (value.len == 0) return error.MissingValue;
                cfg.bitmap = value;
            } else if (std.mem.eql(u8, key, "bmp-colors")) {
                cfg.bmp_colors = try parseBmpColors(value);
            } else if (std.mem.eql(u8, key, "bmp-table")) {
                cfg.bmp_table = try parseBmpTable(value);
            } else if (std.mem.eql(u8, key, "bmp-timer")) {
                if (std.ascii.eqlIgnoreCase(value, "none")) {
                    cfg.bmp_timer_none = true;
                } else cfg.bmp_timer = try parseBmpTimer(value);
            } else if (std.mem.eql(u8, key, "message")) {
                if (value.len == 0) return error.MissingValue;
                cfg.message = value;
            } else if (std.mem.eql(u8, key, "delay")) {
                delay = try parseNum(u32, value);
            } else if (std.mem.eql(u8, key, "root")) {
                cfg.defaults.root = rootValue(diag, line_no, key, value);
            } else if (std.mem.eql(u8, key, "append")) {
                cfg.defaults.append = value;
            } else if (std.mem.eql(u8, key, "addappend")) {
                cfg.defaults.addappend = value;
            } else if (std.mem.eql(u8, key, "vga")) {
                cfg.defaults.vga = try vgaValue(value);
            } else if (std.mem.eql(u8, key, "ramdisk")) {
                cfg.defaults.ramdisk_kib = try ramdiskKib(value);
            } else if (std.mem.eql(u8, key, "literal")) {
                return error.MisplacedKey; // LILO: not in the global section
            } else if (std.mem.eql(u8, key, "resolution")) {
                if (!std.ascii.eqlIgnoreCase(value, "auto")) {
                    const x = std.mem.indexOfAny(u8, value, "xX") orelse return error.Syntax;
                    const w = try parseNum(u32, trim(value[0..x]));
                    const h = try parseNum(u32, trim(value[x + 1 ..]));
                    if (w == 0 or h == 0) return error.Syntax;
                    cfg.resolution = .{ .width = w, .height = h };
                }
            } else if (isEntryKey(key)) {
                return error.MisplacedKey;
            } else return error.UnknownKey;
            continue;
        }

        const e = &entries.items[entries.items.len - 1];
        if (std.mem.eql(u8, key, "label")) {
            if (value.len == 0) return error.MissingValue;
            e.label = value;
        } else if (std.mem.eql(u8, key, "root")) {
            if (e.kind != .linux) return error.MisplacedKey;
            e.root = rootValue(diag, line_no, key, value);
        } else if (std.mem.eql(u8, key, "append")) {
            if (e.kind == .chain) return error.MisplacedKey;
            e.append = value;
        } else if (std.mem.eql(u8, key, "addappend")) {
            if (e.kind == .chain) return error.MisplacedKey;
            e.addappend = value;
        } else if (std.mem.eql(u8, key, "boot-as")) {
            if (e.kind != .chain) return error.MisplacedKey;
            e.drive = .{ .boot_as = try parseNum8(value) };
        } else if (std.mem.eql(u8, key, "map-drive")) {
            if (e.kind != .chain) return error.MisplacedKey;
            if (pending_map != null) return error.MissingValue;
            pending_map = try parseNum8(value);
            pending_line = line_no;
        } else if (std.mem.eql(u8, key, "to")) {
            const from = pending_map orelse return error.MisplacedKey;
            if (e.map_count == max_maps) return error.Syntax;
            e.maps[e.map_count] = .{ from, try parseNum8(value) };
            e.map_count += 1;
            pending_map = null;
        } else if (std.mem.eql(u8, key, "password")) {
            if (value.len != 64 and !std.mem.startsWith(u8, value, password.prefix)) return error.Syntax;
            e.password = value;
        } else if (std.mem.eql(u8, key, "alias")) {
            if (value.len == 0) return error.MissingValue;
            e.alias = value;
        } else if (std.mem.eql(u8, key, "literal")) {
            if (e.kind != .linux) return error.MisplacedKey;
            e.literal = value;
        } else if (std.mem.eql(u8, key, "vga")) {
            if (e.kind != .linux) return error.MisplacedKey;
            e.vga = try vgaValue(value);
        } else if (std.mem.eql(u8, key, "ramdisk")) {
            if (e.kind != .linux) return error.MisplacedKey;
            e.ramdisk_kib = try ramdiskKib(value);
        } else if (std.mem.eql(u8, key, "initrd")) {
            if (e.kind != .linux) return error.MisplacedKey;
            try initrds.append(allocator, value);
        } else if (std.mem.eql(u8, key, "subvol")) {
            if (e.kind == .chain) return error.MisplacedKey;
            e.subvol = value;
        } else if (std.mem.eql(u8, key, "iso")) {
            if (e.kind != .linux) return error.MisplacedKey;
            if (value.len == 0) return error.MissingValue;
            e.iso = value;
        } else if (isGlobalKey(key)) {
            return error.MisplacedKey;
        } else return error.UnknownKey;
    }
    if (pending_map != null) {
        if (diag) |d| d.line = pending_line;
        return error.MissingValue;
    }
    try finishEntry(allocator, &entries, &initrds);

    cfg.entries = try entries.toOwnedSlice(allocator);
    cfg.owned = try owned.toOwnedSlice(allocator);
    if (cfg.timeout == null) cfg.timeout = delay;
    const df = cfg.defaults;
    for (cfg.entries) |*e| {
        if (e.access == .unset) e.access = if (df.access == .unset) .open else df.access;
        e.restricted = e.access != .open;
        e.mandatory = e.access == .mandatory;
        if (df.optional) e.optional = true;
        if (e.kind == .chain and e.drive == .none) e.drive = df.drive;
        if (e.kind == .chain) continue;
        if (e.append == null) e.append = df.append;
        if (e.addappend == null) e.addappend = df.addappend;
        // A `bls` entry gets `root=` and the rest from its files.
        if (e.kind == .bls) continue;
        if (e.root == null) e.root = df.root;
        if (e.read_only == null) e.read_only = df.read_only;
        if (e.vga == null) e.vga = df.vga;
        if (e.ramdisk_kib == null) e.ramdisk_kib = df.ramdisk_kib;
    }

    // Labels must be unique, and `default` must name one.
    for (cfg.entries, 0..) |e, i| {
        for (cfg.entries[0..i]) |prev| {
            const clash = std.mem.eql(u8, prev.label, e.label) or
                (e.alias != null and (std.mem.eql(u8, prev.label, e.alias.?) or
                    (prev.alias != null and std.mem.eql(u8, prev.alias.?, e.alias.?)))) or
                (prev.alias != null and std.mem.eql(u8, prev.alias.?, e.label));
            if (clash) {
                if (diag) |d| d.line = e.line;
                return error.DuplicateLabel;
            }
        }
        if (e.alias != null and std.mem.eql(u8, e.alias.?, e.label)) {
            if (diag) |d| d.line = e.line;
            return error.DuplicateLabel;
        }
    }
    if (cfg.default) |d| if (cfg.find(d) == null) return error.UnknownDefault;
    return cfg;
}

/// One colour of `menu-scheme`: `kbgcrmyw`, upper case for intense (the
/// foreground only).
fn schemeColor(c: u8, background: bool) Error!u8 {
    const n: u8 = switch (std.ascii.toLower(c)) {
        'k' => 0,
        'b' => 1,
        'g' => 2,
        'c' => 3,
        'r' => 4,
        'm' => 5,
        'y' => 6,
        'w' => 7,
        else => return error.Syntax,
    };
    if (std.ascii.isUpper(c)) {
        if (background) return error.Syntax;
        return n + 8;
    }
    return n;
}

/// `menu-scheme = TEXT:HIGHLIGHT:BORDER:TITLE`, each a foreground and a
/// background letter. Only the first is needed; the highlight defaults to the
/// text colours reversed, the others to the text colours.
fn parseScheme(value: []const u8) Error!Scheme {
    var attrs: [4]?u8 = @splat(null);
    var it = std.mem.splitScalar(u8, value, ':');
    var i: usize = 0;
    while (it.next()) |part| : (i += 1) {
        if (i == 4) return error.Syntax;
        const t = trim(part);
        if (t.len == 0 and i != 0) continue; // an empty one keeps the default
        if (t.len != 2) return error.Syntax;
        attrs[i] = (try schemeColor(t[1], true)) << 4 | try schemeColor(t[0], false);
    }
    const text = attrs[0] orelse return error.Syntax;
    return .{
        .text = text,
        .highlight = attrs[1] orelse ((text & 7) << 4 | (text >> 4)),
        .border = attrs[2] orelse text,
        .title = attrs[3] orelse text,
    };
}

/// `root = current` means the running system's root, which a boot loader
/// can't know: the kernel then uses the root it was built with, as LILO
/// documents for an omitted `root`.
fn rootValue(diag: ?*Diagnostic, line: usize, key: []const u8, value: []const u8) ?[]const u8 {
    if (!std.mem.eql(u8, value, "current")) return value;
    Diagnostic.warn(diag, .{ .line = line, .key = key, .kind = .root_current });
    return null;
}

/// `vga =`: `normal`, `extended` or `ext`, `ask`, or a number in decimal or
/// `0x` hexadecimal. Gives the word the kernel's `vga=` takes.
fn vgaValue(value: []const u8) Error![]const u8 {
    if (std.ascii.eqlIgnoreCase(value, "normal")) return "normal";
    if (std.ascii.eqlIgnoreCase(value, "ask")) return "ask";
    if (std.ascii.eqlIgnoreCase(value, "ext") or std.ascii.eqlIgnoreCase(value, "extended")) return "ext";
    const hex = std.mem.startsWith(u8, value, "0x") or std.mem.startsWith(u8, value, "0X");
    _ = (if (hex)
        std.fmt.parseInt(u16, value[2..], 16)
    else
        std.fmt.parseInt(u16, value, 10)) catch return error.Syntax;
    return value;
}

/// `ramdisk =` in KiB: a number with an optional `k` or `m`. Zero means no
/// RAM disk: nothing is passed, and a global size is overridden.
fn ramdiskKib(value: []const u8) Error!?u32 {
    if (value.len == 0) return error.Syntax;
    var digits = value;
    var mult: u32 = 1;
    switch (value[value.len - 1]) {
        'k', 'K' => digits = value[0 .. value.len - 1],
        'm', 'M' => {
            digits = value[0 .. value.len - 1];
            mult = 1024;
        },
        else => {},
    }
    const n = try parseNum(u32, digits);
    const kib = std.math.mul(u32, n, mult) catch return error.Syntax;
    return kib;
}

/// Attaches the pending `initrd` list to the last entry.
fn finishEntry(
    allocator: std.mem.Allocator,
    entries: *std.ArrayList(Entry),
    initrds: *std.ArrayList([]const u8),
) Error!void {
    if (entries.items.len == 0) return;
    entries.items[entries.items.len - 1].initrds = try allocator.dupe([]const u8, initrds.items);
    initrds.clearRetainingCapacity();
}

fn isEntryKey(k: []const u8) bool {
    inline for (.{ "label", "root", "append", "addappend", "literal", "vga", "ramdisk", "read-only", "read-write", "initrd", "subvol", "iso", "restricted", "mandatory", "bypass", "alias", "map-drive", "to", "master-boot" }) |n| {
        if (std.mem.eql(u8, k, n)) return true;
    }
    return false;
}

fn isGlobalKey(k: []const u8) bool {
    inline for (.{ "timeout", "default", "delay", "boot", "boot-as", "prompt", "single-key", "unattended", "nowarn", "serial", "password", "resolution", "menu-title", "menu-scheme", "message" }) |n| {
        if (std.mem.eql(u8, k, n)) return true;
    }
    return false;
}

/// A partition of the boot disk, as an `other =` target may name one.
pub const ChainPartition = struct {
    number: u8,
    /// Given as a device name, such as `/dev/sda2`. The BIOS loader can't tell
    /// which disk that means: only the number counts.
    device_name: bool,
};

/// Reads an `other =` target that selects a partition: a number, or a name
/// under `/dev/` ending in one. Null for anything else.
pub fn chainPartition(target: []const u8) ?ChainPartition {
    var start = target.len;
    while (start > 0 and std.ascii.isDigit(target[start - 1])) start -= 1;
    const device_name = std.mem.startsWith(u8, target, "/dev/");
    if (start != 0 and !device_name) return null;
    const number = std.fmt.parseInt(u8, target[start..], 10) catch return null;
    if (number == 0) return null;
    return .{ .number = number, .device_name = device_name };
}

/// The path part of a config path spec: `LABEL=x:/boot/k` -> `/boot/k`;
/// a plain path is returned unchanged.
pub fn specPath(spec: []const u8) []const u8 {
    inline for (.{ "LABEL=", "UUID=", "PARTUUID=" }) |pre| {
        if (std.mem.startsWith(u8, spec, pre)) {
            if (std.mem.indexOfScalar(u8, spec, ':')) |c| return spec[c + 1 ..];
        }
    }
    return spec;
}

const testing = std.testing;

test "LILO installer keys are accepted anywhere" {
    const text =
        \\map = /boot/map
        \\lba32
        \\compact
        \\bitmap = /boot/b.bmp
        \\bmp-colors = 1,,0,2,,0
        \\timeout = 5
        \\image = /k
        \\label = a
        \\lba32
        \\map = /x
        \\
    ;
    var d = Diagnostic{};
    var c = try parse(testing.allocator, text, &d);
    defer c.deinit();
    try testing.expectEqual(@as(?u32, 5), c.timeout);
    try testing.expectEqual(@as(usize, 1), c.entries.len);
    try testing.expectError(error.UnknownKey, parse(testing.allocator, "bogus = /dev/sda\n", null));
}

test "ignored keys are listed once each, and graphics keys marked reserved" {
    var d = Diagnostic{};
    var c = try parse(testing.allocator, "map = /m\nlba32\nbmp-retain\nimage = /k\nmap = /n\n", &d);
    defer c.deinit();
    const got = d.ignoredSlice();
    try testing.expectEqual(@as(usize, 3), got.len);
    try testing.expectEqualStrings("map", got[0].key);
    try testing.expect(got[0].kind == .installer);
    try testing.expectEqualStrings("bmp-retain", got[2].key);
    try testing.expect(got[2].kind == .reserved);
}

test "global kernel settings are defaults for every entry" {
    const text =
        \\root = /dev/sda1
        \\append = "quiet"
        \\read-only
        \\vga = ask
        \\ramdisk = 4m
        \\delay = 30
        \\image = /a
        \\label = a
        \\image = /b
        \\label = b
        \\root = /dev/sdb2
        \\append = "debug"
        \\addappend = "x=1"
        \\read-write
        \\vga = 0x317
        \\ramdisk = 0
        \\other = windows
        \\
    ;
    var c = try parse(testing.allocator, text, null);
    defer c.deinit();
    try testing.expectEqual(@as(?u32, 30), c.timeout);
    try testing.expectEqualStrings("/dev/sda1", c.entries[0].root.?);
    try testing.expectEqualStrings("quiet", c.entries[0].append.?);
    try testing.expectEqual(@as(?bool, true), c.entries[0].read_only);
    try testing.expectEqualStrings("ask", c.entries[0].vga.?);
    try testing.expectEqual(@as(?u32, 4096), c.entries[0].ramdisk_kib);
    try testing.expectEqualStrings("/dev/sdb2", c.entries[1].root.?);
    try testing.expectEqualStrings("debug", c.entries[1].append.?);
    try testing.expectEqualStrings("x=1", c.entries[1].addappend.?);
    try testing.expectEqual(@as(?bool, false), c.entries[1].read_only);
    try testing.expectEqualStrings("0x317", c.entries[1].vga.?);
    try testing.expectEqual(@as(?u32, 0), c.entries[1].ramdisk_kib);
    // A chainload entry gets none of it.
    try testing.expectEqual(@as(?[]const u8, null), c.entries[2].root);
}

test "timeout beats delay; bad values; literal is not global" {
    var c = try parse(testing.allocator, "delay = 9\ntimeout = 5\n", null);
    defer c.deinit();
    try testing.expectEqual(@as(?u32, 5), c.timeout);
    try testing.expectError(error.Syntax, parse(testing.allocator, "vga = sideways\n", null));
    try testing.expectError(error.Syntax, parse(testing.allocator, "ramdisk = lots\n", null));
    try testing.expectError(error.MisplacedKey, parse(testing.allocator, "literal = ro\n", null));
    try testing.expectError(error.MisplacedKey, parse(testing.allocator, "other = windows\nvga = ask\n", null));
}

test "a backslash joins lines; root = current passes no root" {
    const text = "image = /k\n  append = \"noapic acpi=off \\\n      pnpbios=off\"\n  root = current\nimage = /l\n";
    var d = Diagnostic{};
    var c = try parse(testing.allocator, text, &d);
    defer c.deinit();
    try testing.expectEqualStrings("noapic acpi=off pnpbios=off", c.entries[0].append.?);
    try testing.expectEqual(@as(?[]const u8, null), c.entries[0].root);
    try testing.expectEqual(@as(usize, 1), d.warningSlice().len);
    try testing.expectEqual(@as(usize, 4), d.warningSlice()[0].line);
}

test "alias, single-key, password levels and optional" {
    const h = "5e884898da28047151d0e56f8dc6292773603d0d6aabbdd62a11ef721d1542d8";
    const text = "single-key\nrestricted\noptional\ndefault = old\npassword = " ++ h ++
        "\nimage = /a\nlabel = new\nalias = old\nimage = /b\nlabel = b\nbypass\nmandatory = no\nimage = /c\nlabel = c\nmandatory\npassword = " ++ h ++ "\n";
    var c = try parse(testing.allocator, text, null);
    defer c.deinit();
    try testing.expect(c.single_key);
    try testing.expectEqual(@as(usize, 0), c.defaultIndex());
    try testing.expectEqual(@as(?usize, 0), c.find("old"));
    try testing.expect(c.entries[0].restricted and !c.entries[0].mandatory and c.entries[0].optional);
    try testing.expect(!c.entries[1].restricted);
    try testing.expect(c.entries[2].mandatory and c.entries[2].restricted and c.entries[2].password != null);
    try testing.expectError(error.DuplicateLabel, parse(testing.allocator, "image = /a\nlabel = a\nimage = /b\nlabel = b\nalias = a\n", null));
    try testing.expectError(error.MisplacedKey, parse(testing.allocator, "bypass\n", null));
    try testing.expectError(error.MisplacedKey, parse(testing.allocator, "image = /a\nsingle-key\n", null));
}

test "keys that need the disk or the machine are accepted and noted" {
    var d = Diagnostic{};
    var c = try parse(testing.allocator, "nokbdefault = a\nimage = /a\nlabel = a\nlock\nfallback = \"single\"\nvmwarn\n", &d);
    defer c.deinit();
    try testing.expectEqual(@as(usize, 4), d.ignoredSlice().len);
    try testing.expect(d.ignoredSlice()[0].kind == .unsupported);
}

test "bitmap, bmp-colors, bmp-table and bmp-timer" {
    var c = try parse(testing.allocator, "bitmap = /boot/b.bmp\nbmp-colors = 7,,0,0,7\nbmp-table = 10,5,2,8,30,6\nbmp-timer = 60p,400p,15,1\nimage = /k\nlabel = k\n", null);
    defer c.deinit();
    try testing.expectEqualStrings("/boot/b.bmp", c.bitmap.?);
    try testing.expectEqual(@as(?u8, 7), c.bmp_colors.?.fg);
    try testing.expectEqual(@as(?u8, null), c.bmp_colors.?.bg);
    try testing.expectEqual(@as(?u8, 7), c.bmp_colors.?.hbg);
    const t = c.bmp_table.?;
    try testing.expectEqual(@as(u16, 72), t.x);
    try testing.expectEqual(@as(u16, 64), t.y);
    try testing.expectEqual(@as(u8, 2), t.cols);
    try testing.expectEqual(@as(u8, 6), t.rows); // the spill
    try testing.expectEqual(@as(u16, 240), t.xsep);
    try testing.expectEqual(@as(u16, 60), c.bmp_timer.?.x);
    try testing.expectEqual(@as(?u8, 15), c.bmp_timer.?.fg);
    var n = try parse(testing.allocator, "bmp-timer = none\nimage = /k\nlabel = k\n", null);
    defer n.deinit();
    try testing.expect(n.bmp_timer_none and n.bmp_timer == null);
    try testing.expectError(error.Syntax, parse(testing.allocator, "bmp-table = 10\n", null));
    try testing.expectError(error.Syntax, parse(testing.allocator, "bmp-table = 0,5\n", null));
    try testing.expectError(error.Syntax, parse(testing.allocator, "bmp-colors = 1,2,3,4,5,6,7\n", null));
}

test "menu-title, menu-scheme and message" {
    var c = try parse(testing.allocator, "menu-title = \" John's Computer \"\nmessage = /boot/msg.txt\nmenu-scheme = Wm\n", null);
    defer c.deinit();
    try testing.expectEqualStrings(" John's Computer ", c.menu_title.?);
    try testing.expectEqualStrings("/boot/msg.txt", c.message.?);
    // Intense white (15) on magenta (5); the highlight is the reverse.
    try testing.expectEqual(@as(u8, 0x5F), c.menu_scheme.?.text);
    try testing.expectEqual(@as(u8, 0x75), c.menu_scheme.?.highlight);
    var d = try parse(testing.allocator, "menu-scheme = wr:bw:wr:Yr\n", null);
    defer d.deinit();
    try testing.expectEqual(@as(u8, 0x47), d.menu_scheme.?.text);
    try testing.expectEqual(@as(u8, 0x71), d.menu_scheme.?.highlight);
    try testing.expectEqual(@as(u8, 0x4E), d.menu_scheme.?.title);
    try testing.expectError(error.Syntax, parse(testing.allocator, "menu-scheme = xx\n", null));
    try testing.expectError(error.Syntax, parse(testing.allocator, "menu-scheme = wW\n", null));
    try testing.expectError(error.MisplacedKey, parse(testing.allocator, "image = /k\nmessage = /m\n", null));
}

test "boot, unattended and nowarn" {
    var c = try parse(testing.allocator, "boot = /dev/sda\nunattended\nnowarn\nverbose = 3\ntimeout = 5\n", null);
    defer c.deinit();
    try testing.expectEqualStrings("/dev/sda", c.boot.?);
    try testing.expect(c.unattended and c.nowarn);
    try testing.expectError(error.MisplacedKey, parse(testing.allocator, "image = /k\nboot = /dev/sda\n", null));
}

test "boot-as, master-boot and map-drive" {
    const text =
        \\master-boot
        \\image = /k
        \\other = /dev/sda2
        \\other = /dev/sda3
        \\  boot-as = 0x81
        \\other = /dev/sda4
        \\  map-drive = 0x80
        \\  to = 0x81
        \\  map-drive = 129
        \\  to = 128
        \\  loader = chain
        \\  table = /dev/sda
        \\  change
        \\    automatic
        \\
    ;
    var d = Diagnostic{};
    var c = try parse(testing.allocator, text, &d);
    defer c.deinit();
    try testing.expect(c.entries[0].drive == .none); // a Linux entry
    try testing.expect(c.entries[1].drive == .master);
    try testing.expectEqual(@as(u8, 0x81), c.entries[2].drive.boot_as);
    try testing.expectEqual(@as(u8, 2), c.entries[3].map_count);
    try testing.expectEqual([2]u8{ 0x81, 0x80 }, c.entries[3].maps[1]);
    try testing.expectEqual(@as(usize, 4), d.ignoredSlice().len);
    try testing.expectError(error.MissingValue, parse(testing.allocator, "other = windows\nmap-drive = 0x80\n", null));
    try testing.expectError(error.MisplacedKey, parse(testing.allocator, "image = /k\nboot-as = 0x80\n", null));
    try testing.expectError(error.MisplacedKey, parse(testing.allocator, "other = windows\nto = 0x80\n", null));
}

test "resolution key" {
    var c = try parse(testing.allocator, "resolution = 1280x720\nimage = /k\nlabel = a\n", null);
    defer c.deinit();
    try testing.expectEqual(@as(u32, 1280), c.resolution.?.width);
    try testing.expectEqual(@as(u32, 720), c.resolution.?.height);
    var a = try parse(testing.allocator, "resolution = auto\nimage = /k\nlabel = a\n", null);
    defer a.deinit();
    try testing.expect(a.resolution == null);
    try testing.expectError(error.Syntax, parse(testing.allocator, "resolution = 1280\n", null));
    try testing.expectError(error.Syntax, parse(testing.allocator, "resolution = 0x0\n", null));
}

test "iso key and specPath" {
    var c = try parse(testing.allocator, "image = /boot/vmlinuz\n  iso = LABEL=data:/isos/r.iso\n", null);
    defer c.deinit();
    try testing.expectEqualStrings("LABEL=data:/isos/r.iso", c.entries[0].iso.?);
    try testing.expectEqualStrings("/isos/r.iso", specPath(c.entries[0].iso.?));
    try testing.expectEqualStrings("/plain", specPath("/plain"));
    try testing.expectError(error.MisplacedKey, parse(testing.allocator, "other = windows\n  iso = /x.iso\n", null));
}

test "the example from the spec parses" {
    const text =
        \\# /boot/dklilo.conf
        \\timeout = 50                     # tenths of a second, as in LILO
        \\default = dkrescue
        \\serial  = 0,115200
        \\
        \\image   = /boot/vmlinuz-6.19-dkrescue
        \\    label  = dkrescue
        \\    root   = PARTUUID=4a6f8c21-02
        \\    append = "ro quiet"
        \\
        \\image   = /boot/vmlinuz-6.19-dkrescue
        \\    label  = dkrescue-safe
        \\    root   = PARTUUID=4a6f8c21-02
        \\    append = "ro nomodeset"
        \\
        \\other   = windows                # finds Windows automatically
        \\    label  = Windows
    ;
    var c = try parse(testing.allocator, text, null);
    defer c.deinit();
    try testing.expectEqual(@as(?u32, 50), c.timeout);
    try testing.expectEqual(@as(u8, 0), c.serial.?.port);
    try testing.expectEqual(@as(u32, 115200), c.serial.?.baud);
    try testing.expectEqual(@as(usize, 3), c.entries.len);
    try testing.expectEqualStrings("ro quiet", c.entries[0].append.?);
    try testing.expectEqualStrings("PARTUUID=4a6f8c21-02", c.entries[1].root.?);
    try testing.expectEqual(EntryKind.chain, c.entries[2].kind);
    try testing.expectEqualStrings("windows", c.entries[2].target);
    try testing.expectEqual(@as(usize, 0), c.defaultIndex());
}

test "defaults: label from the image name, first entry, several initrds" {
    var c = try parse(testing.allocator,
        \\image = /boot/vmlinuz
        \\initrd = /boot/a.img
        \\initrd = /boot/b.img
        \\image = LABEL=other:/vmlinuz-2
        \\
    , null);
    defer c.deinit();
    try testing.expectEqualStrings("vmlinuz", c.entries[0].label);
    try testing.expectEqual(@as(usize, 2), c.entries[0].initrds.len);
    try testing.expectEqualStrings("/boot/b.img", c.entries[0].initrds[1]);
    try testing.expectEqual(@as(usize, 0), c.entries[1].initrds.len);
    try testing.expectEqual(@as(?u32, null), c.timeout);
}

test "# inside quotes is text; CRLF is fine" {
    var c = try parse(testing.allocator, "image = /k\r\nappend = \"a # b\" # comment\r\n", null);
    defer c.deinit();
    try testing.expectEqualStrings("a # b", c.entries[0].append.?);
}

test "errors carry the line number" {
    var d = Diagnostic{};
    try testing.expectError(error.UnknownKey, parse(testing.allocator, "timeout = 5\nbogus = 1\n", &d));
    try testing.expectEqual(@as(usize, 2), d.line);
    try testing.expectError(error.Syntax, parse(testing.allocator, "timeout = abc\n", &d));
    try testing.expectError(error.Syntax, parse(testing.allocator, "image = /k\nappend = \"oops\n", &d));
    try testing.expectError(error.MisplacedKey, parse(testing.allocator, "label = x\n", &d));
    try testing.expectError(error.MisplacedKey, parse(testing.allocator, "image = /k\ntimeout = 5\n", &d));
    try testing.expectError(error.MisplacedKey, parse(testing.allocator, "other = windows\nroot = x\n", &d));
    try testing.expectError(error.DuplicateLabel, parse(testing.allocator, "image = /a/k\nimage = /b/k\n", &d));
    try testing.expectEqual(@as(usize, 2), d.line);
    try testing.expectError(error.UnknownDefault, parse(testing.allocator, "default = nope\nimage = /k\n", &d));
    try testing.expectError(error.Syntax, parse(testing.allocator, "serial = 0,0\n", &d));
}

test "empty config is valid (the prompt takes over)" {
    var c = try parse(testing.allocator, "# nothing\n", null);
    defer c.deinit();
    try testing.expectEqual(@as(usize, 0), c.entries.len);
}

test "password must be a hash, in one of its forms" {
    try testing.expectError(error.Syntax, parse(testing.allocator, "password = hunter2\n", null));
    var salted = try parse(testing.allocator, "password = pbkdf2-sha256$1000$0011223344556677$" ++
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\nimage = /k\n", null);
    defer salted.deinit();
    try testing.expect(salted.passwordUsable());
    const hash = "abababababababababababababababababababababababababababababababab";
    var c = try parse(testing.allocator, "password = " ++ hash ++ "\nimage = /k\nrestricted\n", null);
    defer c.deinit();
    try testing.expect(c.entries[0].restricted);
    try testing.expect(c.passwordUsable());
    var odd = try parse(testing.allocator, "password = " ++ @as([64]u8, @splat('z')) ++ "\nimage = /k\n", null);
    defer odd.deinit();
    try testing.expect(!odd.passwordUsable());
}

test "a failed parse frees what it had built" {
    try testing.expectError(error.UnknownKey, parse(testing.allocator, "image = /a\ninitrd = /b\nimage = /c\nbogus = 1\n", null));
}

test "a flag set to no is off; a byte order mark is ignored" {
    for ([_][]const u8{ "no", "false", "off", "0" }) |no| {
        var buf: [128]u8 = undefined;
        var c = try parse(testing.allocator, try std.fmt.bufPrint(&buf, "prompt = {s}\nimage = /k\nrestricted = {s}\n", .{ no, no }), null);
        defer c.deinit();
        try testing.expect(!c.prompt);
        try testing.expect(!c.entries[0].restricted);
    }
    var c = try parse(testing.allocator, "prompt\nimage = /k\nrestricted = yes\n", null);
    defer c.deinit();
    try testing.expect(c.prompt and c.entries[0].restricted);
    var bom = try parse(testing.allocator, "\xEF\xBB\xBFtimeout = 5\n", null);
    defer bom.deinit();
    try testing.expectEqual(@as(?u32, 5), bom.timeout);
    try testing.expectError(error.MissingValue, parse(testing.allocator, "image = /k\niso =\n", null));
}

test "repeated keys and ignored values are noted, not refused" {
    var d = Diagnostic{};
    var c = try parse(testing.allocator, "timeout = 1\ntimeout = 2\nserial = 0,9600,8n1\nimage = /k\nlabel = a\nimage = /l\nlabel = b\nroot = x\nroot = y\n", &d);
    defer c.deinit();
    try testing.expectEqual(@as(?u32, 2), c.timeout);
    const w = d.warningSlice();
    try testing.expectEqual(@as(usize, 3), w.len);
    try testing.expectEqual(@as(usize, 2), w[0].line);
    try testing.expectEqualStrings("serial", w[1].key);
    try testing.expectEqualStrings("root", w[2].key);
}

test "chainPartition takes numbers and /dev names, nothing else" {
    try testing.expectEqual(ChainPartition{ .number = 2, .device_name = false }, chainPartition("2").?);
    try testing.expectEqual(ChainPartition{ .number = 12, .device_name = true }, chainPartition("/dev/nvme0n1p12").?);
    for ([_][]const u8{ "windows", "disk2", "/EFI/tools/backup2", "/dev/sda", "0", "", "999" }) |t| {
        try testing.expect(chainPartition(t) == null);
    }
}
