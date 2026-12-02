//! The graphics menu: a BMP picture with the entries drawn over it in a
//! built-in 8x16 font, as LILO's `bitmap` menu looked.
//!
//! Everything is drawn into a 640x480 canvas of 0x00RRGGBB pixels; the
//! firmware-specific `Backend` shows it (scaled up by a whole number on big
//! screens) and reads the keys. Keeping the drawing here, away from the
//! firmware, is what lets it be tested.

const std = @import("std");
const font = @import("font8x16.zig");
const cons = @import("console.zig");
const config = @import("config.zig");

const Key = cons.Key;

pub const width = 640;
pub const height = 480;
pub const cols = width / font.width;
pub const rows = height / font.height;

// ---- BMP -------------------------------------------------------------------

pub const BmpError = error{
    /// Not a BMP file, or a damaged header.
    NotBmp,
    /// A BMP of a kind this decoder doesn't read (compressed, 16 or 32 bits).
    Unsupported,
    /// The file ends before the picture does.
    Truncated,
    TooBig,
    OutOfMemory,
};

pub const Bmp = struct {
    width: u32,
    height: u32,
    /// The picture's colours as 0x00RRGGBB; empty for 24-bit pictures.
    palette: [256]u32 = @splat(0),
    palette_len: u16 = 0,
    /// Top row first.
    pixels: []u32,

    pub fn deinit(self: *Bmp, allocator: std.mem.Allocator) void {
        allocator.free(self.pixels);
        self.* = undefined;
    }
};

fn u16le(d: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, d[at..][0..2], .little);
}
fn u32le(d: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, d[at..][0..4], .little);
}
fn i32le(d: []const u8, at: usize) i32 {
    return std.mem.readInt(i32, d[at..][0..4], .little);
}

/// Decodes an uncompressed BMP of 1, 4, 8 or 24 bits per pixel.
pub fn decodeBmp(allocator: std.mem.Allocator, d: []const u8) BmpError!Bmp {
    if (d.len < 54 or d[0] != 'B' or d[1] != 'M') return error.NotBmp;
    const off = u32le(d, 10);
    const dib = u32le(d, 14);
    if (dib < 40) return error.Unsupported; // OS/2 headers
    const w_signed = i32le(d, 18);
    const h_signed = i32le(d, 22);
    if (u16le(d, 26) != 1 or w_signed <= 0 or h_signed == 0 or h_signed == std.math.minInt(i32)) return error.NotBmp;
    const bpp = u16le(d, 28);
    if (u32le(d, 30) != 0) return error.Unsupported;
    if (bpp != 1 and bpp != 4 and bpp != 8 and bpp != 24) return error.Unsupported;
    const w: u32 = @intCast(w_signed);
    const top_down = h_signed < 0;
    const h: u32 = @abs(h_signed);
    if (w > 2048 or h > 2048) return error.TooBig;

    var bmp = Bmp{ .width = w, .height = h, .pixels = &.{} };
    if (bpp <= 8) {
        const max_colours: u32 = @as(u32, 1) << @intCast(bpp);
        var n = u32le(d, 46);
        if (n == 0 or n > max_colours) n = max_colours;
        const at = 14 + @as(usize, dib);
        if (at + n * 4 > d.len) return error.Truncated;
        for (0..n) |i| {
            const e = d[at + i * 4 ..][0..4];
            bmp.palette[i] = @as(u32, e[2]) << 16 | @as(u32, e[1]) << 8 | e[0];
        }
        bmp.palette_len = @intCast(n);
    }

    const stride: usize = (@as(usize, w) * bpp + 31) / 32 * 4;
    if (@as(usize, off) + stride * h > d.len) return error.Truncated;
    const pixels = allocator.alloc(u32, @as(usize, w) * h) catch return error.OutOfMemory;
    for (0..h) |y| {
        const src_row = if (top_down) y else h - 1 - y;
        const row = d[off + src_row * stride ..][0..stride];
        for (0..w) |x| {
            pixels[y * w + x] = switch (bpp) {
                24 => @as(u32, row[x * 3 + 2]) << 16 | @as(u32, row[x * 3 + 1]) << 8 | row[x * 3],
                8 => bmp.palette[row[x]],
                4 => bmp.palette[(row[x / 2] >> @as(u3, if (x % 2 == 0) 4 else 0)) & 15],
                else => bmp.palette[(row[x / 8] >> @as(u3, @intCast(7 - x % 8))) & 1],
            };
        }
    }
    bmp.pixels = pixels;
    return bmp;
}

// ---- the screen --------------------------------------------------------------

/// What the firmware provides.
pub const Backend = struct {
    ctx: *anyopaque,
    /// Shows rows `y0` to `y1` (exclusive) of the canvas.
    flush: *const fn (ctx: *anyopaque, canvas: []const u32, y0: u32, y1: u32) void,
    getKey: *const fn (ctx: *anyopaque, timeout_ms: ?u32) Key,
};

/// The VGA colours, for `setAttr`, as 0x00RRGGBB.
const vga_colours = [16]u32{
    0x000000, 0x0000AA, 0x00AA00, 0x00AAAA, 0xAA0000, 0xAA00AA, 0xAA5500, 0xAAAAAA,
    0x555555, 0x5555FF, 0x55FF55, 0x55FFFF, 0xFF5555, 0xFF55FF, 0xFFFF55, 0xFFFFFF,
};

const text_grey: u32 = 0xAAAAAA;

pub const Screen = struct {
    allocator: std.mem.Allocator,
    canvas: []u32,
    /// The picture the canvas is repainted from (black without one).
    picture: []u32,
    palette: [256]u32,
    palette_len: u16,
    backend: Backend,
    row: u16 = 0,
    col: u16 = 0,
    fg: u32 = text_grey,
    /// Null: the picture shows through.
    bg: ?u32 = 0,
    shadow: ?u32 = null,
    /// Canvas rows changed since the last flush.
    dirty_lo: u32 = height,
    dirty_hi: u32 = 0,

    /// `bmp` is copied (cut to 640x480 if larger), not kept.
    pub fn init(allocator: std.mem.Allocator, backend: Backend, bmp: ?Bmp) error{OutOfMemory}!Screen {
        const canvas = try allocator.alloc(u32, width * height);
        errdefer allocator.free(canvas);
        const picture = try allocator.alloc(u32, width * height);
        @memset(picture, 0);
        var s = Screen{
            .allocator = allocator,
            .canvas = canvas,
            .picture = picture,
            .palette = @splat(0),
            .palette_len = 0,
            .backend = backend,
        };
        if (bmp) |b| {
            s.palette = b.palette;
            s.palette_len = b.palette_len;
            for (0..@min(b.height, height)) |y| {
                const n = @min(b.width, width);
                @memcpy(picture[y * width ..][0..n], b.pixels[y * b.width ..][0..n]);
            }
        }
        s.repaint();
        return s;
    }

    pub fn deinit(self: *Screen) void {
        self.allocator.free(self.canvas);
        self.allocator.free(self.picture);
    }

    fn repaint(self: *Screen) void {
        @memcpy(self.canvas, self.picture);
        self.dirty_lo = 0;
        self.dirty_hi = height;
    }

    /// Shows what has changed since the last call.
    pub fn flush(self: *Screen) void {
        if (self.dirty_lo >= self.dirty_hi) return;
        self.backend.flush(self.backend.ctx, self.canvas, self.dirty_lo, self.dirty_hi);
        self.dirty_lo = height;
        self.dirty_hi = 0;
    }

    fn touch(self: *Screen, y0: u32, y1: u32) void {
        self.dirty_lo = @min(self.dirty_lo, y0);
        self.dirty_hi = @max(self.dirty_hi, y1);
    }

    /// One character with its top left corner at pixel (`x`, `y`).
    fn glyphAt(self: *Screen, x: u32, y: u32, ch: u8, fg: u32, bg: ?u32, shadow: ?u32) void {
        if (x + font.width > width or y + font.height > height) return;
        for (0..font.height) |gy| {
            const line = self.canvas[(y + gy) * width + x ..][0..font.width];
            if (bg) |c| {
                @memset(line, c);
            } else {
                @memcpy(line, self.picture[(y + gy) * width + x ..][0..font.width]);
            }
        }
        const g = &font.glyphs[if (ch >= font.first and ch <= font.last) ch - font.first else '?' - font.first];
        if (shadow) |c| self.stamp(x + 1, y + 1, g, c);
        self.stamp(x, y, g, fg);
        self.touch(y, y + font.height);
    }

    /// Sets the pixels of a glyph, as far as the canvas goes.
    fn stamp(self: *Screen, x: u32, y: u32, g: *const [16]u8, c: u32) void {
        for (g, 0..) |bits, gy| {
            if (y + gy >= height) break;
            for (0..font.width) |gx| {
                if (x + gx >= width) break;
                if (bits & (@as(u8, 0x80) >> @intCast(gx)) != 0) self.canvas[(y + gy) * width + x + gx] = c;
            }
        }
    }

    /// Text at a pixel position, `max` characters at most.
    fn textAt(self: *Screen, x: u32, y: u32, text: []const u8, max: usize, fg: u32, bg: ?u32, shadow: ?u32) void {
        for (text[0..@min(text.len, max)], 0..) |ch, i| self.glyphAt(x + @as(u32, @intCast(i)) * font.width, y, ch, fg, bg, shadow);
    }

    // ---- Console, for the menu's prompts and the command-line editor ----

    pub fn console(self: *Screen) cons.Console {
        return .{ .ctx = self, .vtable = &vt };
    }

    const vt = cons.Console.VTable{
        .clear = vClear,
        .moveTo = vMoveTo,
        .setHighlight = vSetHighlight,
        .setAttr = vSetAttr,
        .puts = vPuts,
        .getKey = vGetKey,
        .size = vSize,
    };

    fn me(ctx: *anyopaque) *Screen {
        return @ptrCast(@alignCast(ctx));
    }
    fn vClear(ctx: *anyopaque) void {
        const s = me(ctx);
        s.repaint();
        s.row = 0;
        s.col = 0;
    }
    fn vMoveTo(ctx: *anyopaque, row: u16, col: u16) void {
        me(ctx).row = row;
        me(ctx).col = col;
    }
    fn vSetHighlight(ctx: *anyopaque, on: bool) void {
        const s = me(ctx);
        s.fg = if (on) 0 else text_grey;
        s.bg = if (on) text_grey else 0;
        s.shadow = null;
    }
    fn vSetAttr(ctx: *anyopaque, attr: u8) void {
        const s = me(ctx);
        s.fg = vga_colours[attr & 15];
        s.bg = vga_colours[(attr >> 4) & 7];
        s.shadow = null;
    }
    fn vPuts(ctx: *anyopaque, text: []const u8) void {
        const s = me(ctx);
        for (text) |ch| {
            switch (ch) {
                '\n' => {
                    s.row += 1;
                    s.col = 0;
                },
                '\r' => s.col = 0,
                else => {
                    s.glyphAt(@as(u32, s.col) * font.width, @as(u32, s.row) * font.height, ch, s.fg, s.bg, s.shadow);
                    s.col +|= 1;
                },
            }
        }
    }
    fn vGetKey(ctx: *anyopaque, timeout_ms: ?u32) Key {
        const s = me(ctx);
        s.flush();
        return s.backend.getKey(s.backend.ctx, timeout_ms);
    }
    fn vSize(_: *anyopaque) cons.Size {
        return .{ .rows = rows, .cols = cols };
    }

    // ---- The menu ----

    /// A colour of the picture's palette, or `default` when `index` is not
    /// given or the picture has no such colour.
    fn palette_(self: *const Screen, index: ?u8, default: ?u32) ?u32 {
        const i = index orelse return default;
        return if (i < self.palette_len) self.palette[i] else default;
    }

    /// Draws the entries as `bmp-table` lays them out, the selected one in
    /// the `bmp-colors` for it. Call after `clear`.
    pub fn drawEntries(self: *Screen, cfg: *const config.Config, sel: usize) void {
        const t = cfg.bmp_table orelse default_table;
        const c = cfg.bmp_colors orelse config.BmpColors{};
        const fg = self.palette_(c.fg, text_grey).?;
        const bg = self.palette_(c.bg, null);
        const sh = self.palette_(c.sh, null);
        const hfg = self.palette_(c.hfg, if (c.hbg == null) 0 else fg).?;
        const hbg = self.palette_(c.hbg, if (c.hfg == null) text_grey else null);
        const hsh = self.palette_(c.hsh, null);

        const per_page: usize = @as(usize, t.cols) * t.rows;
        const first = if (sel < per_page) 0 else sel - per_page + 1;
        const shown = @min(per_page, cfg.entries.len - first);
        for (0..shown) |i| {
            const idx = first + i;
            const x = @as(u32, t.x) + @as(u32, @intCast(i / t.rows)) * t.xsep;
            const y = @as(u32, t.y) + @as(u32, @intCast(i % t.rows)) * font.height;
            // Room for the label between this column and the next.
            const room: usize = if (t.cols > 1) t.xsep / font.width else (width - @min(x, width)) / font.width;
            var line: [cols]u8 = undefined;
            const label = cfg.entries[idx].label;
            const n = @min(@min(label.len + 2, room), line.len);
            @memset(line[0..n], ' ');
            if (n > 2) @memcpy(line[1..][0 .. n - 2], label[0 .. n - 2]);
            if (idx == sel) {
                self.textAt(x, y, line[0..n], n, hfg, hbg, hsh);
            } else {
                self.textAt(x, y, line[0..n], n, fg, bg, sh);
            }
        }
    }

    /// Draws the countdown where `bmp-timer` puts it (nowhere without one).
    pub fn drawTimer(self: *Screen, cfg: *const config.Config, secs: u32) void {
        if (cfg.bmp_timer_none) return;
        const t = cfg.bmp_timer orelse return;
        var buf: [16]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{d:>3} s ", .{secs}) catch return;
        self.textAt(t.x, t.y, text, text.len, self.palette_(t.fg, text_grey).?, self.palette_(t.bg, null), self.palette_(t.sh, null));
    }
};

/// Where the entries go without a `bmp-table`: well inside the picture.
pub const default_table = config.BmpTable{ .x = 80, .y = 160 };

// ---- Scaling -----------------------------------------------------------------

/// The largest whole factor by which the 640x480 canvas fits a screen; 0 if
/// the screen is smaller than the canvas.
pub fn scaleFor(screen_w: u32, screen_h: u32) u32 {
    return @min(screen_w / width, screen_h / height);
}

/// Writes canvas rows `y0` to `y1`, each pixel repeated `s` times across and
/// down, into `out` (rows of `width * s` pixels).
pub fn scaleRows(out: []u32, canvas: []const u32, y0: u32, y1: u32, s: u32) void {
    const out_w = width * s;
    var o: usize = 0;
    for (y0..y1) |y| {
        const first = o;
        for (0..width) |x| {
            @memset(out[o + x * s ..][0..s], canvas[y * width + x]);
        }
        o += out_w;
        for (1..s) |_| {
            @memcpy(out[o..][0..out_w], out[first..][0..out_w]);
            o += out_w;
        }
    }
}

// ---- Tests -------------------------------------------------------------------

const testing = std.testing;

/// A BMP in memory: `w` x `h`, `bpp` bits, `rows` bottom row first, rows
/// already padded.
fn makeBmp(a: std.mem.Allocator, w: u32, h: i32, bpp: u16, palette: []const u32, data: []const u8) ![]u8 {
    const pal_bytes = palette.len * 4;
    const off: u32 = 54 + @as(u32, @intCast(pal_bytes));
    const out = try a.alloc(u8, off + data.len);
    @memset(out, 0);
    out[0] = 'B';
    out[1] = 'M';
    std.mem.writeInt(u32, out[2..6], @intCast(out.len), .little);
    std.mem.writeInt(u32, out[10..14], off, .little);
    std.mem.writeInt(u32, out[14..18], 40, .little);
    std.mem.writeInt(i32, out[18..22], @intCast(w), .little);
    std.mem.writeInt(i32, out[22..26], h, .little);
    std.mem.writeInt(u16, out[26..28], 1, .little);
    std.mem.writeInt(u16, out[28..30], bpp, .little);
    std.mem.writeInt(u32, out[46..50], @intCast(palette.len), .little);
    for (palette, 0..) |c, i| {
        out[54 + i * 4] = @truncate(c);
        out[54 + i * 4 + 1] = @truncate(c >> 8);
        out[54 + i * 4 + 2] = @truncate(c >> 16);
    }
    @memcpy(out[off..], data);
    return out;
}

test "a 4-bit BMP is decoded bottom row first, with its padding" {
    // 3x2, two colours of the palette; a row is 2 bytes of pixels + 2 padding.
    const file = try makeBmp(testing.allocator, 3, 2, 4, &.{ 0x000000, 0xFF0000, 0x00FF00 }, &.{
        0x12, 0x10, 0, 0, // bottom row: 1 2 1
        0x21, 0x20, 0, 0, // top row: 2 1 2
    });
    defer testing.allocator.free(file);
    var b = try decodeBmp(testing.allocator, file);
    defer b.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 3), b.width);
    try testing.expectEqualSlices(u32, &.{ 0x00FF00, 0xFF0000, 0x00FF00, 0xFF0000, 0x00FF00, 0xFF0000 }, b.pixels);
}

test "8-bit, 1-bit and 24-bit BMPs, and a top-down one" {
    const f8 = try makeBmp(testing.allocator, 2, -1, 8, &.{ 0x111111, 0x222222 }, &.{ 1, 0, 0, 0 });
    defer testing.allocator.free(f8);
    var b8 = try decodeBmp(testing.allocator, f8);
    defer b8.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, &.{ 0x222222, 0x111111 }, b8.pixels);

    const f1 = try makeBmp(testing.allocator, 9, 1, 1, &.{ 0, 0xFFFFFF }, &.{ 0b1010_0000, 0b1000_0000, 0, 0 });
    defer testing.allocator.free(f1);
    var b1 = try decodeBmp(testing.allocator, f1);
    defer b1.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 0xFFFFFF), b1.pixels[0]);
    try testing.expectEqual(@as(u32, 0), b1.pixels[1]);
    try testing.expectEqual(@as(u32, 0xFFFFFF), b1.pixels[2]);
    try testing.expectEqual(@as(u32, 0xFFFFFF), b1.pixels[8]);

    // 24-bit stores blue, green, red; a 1-pixel row is padded to 4 bytes.
    const f24 = try makeBmp(testing.allocator, 1, 1, 24, &.{}, &.{ 0x30, 0x20, 0x10, 0 });
    defer testing.allocator.free(f24);
    var b24 = try decodeBmp(testing.allocator, f24);
    defer b24.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 0x102030), b24.pixels[0]);
}

test "bad BMPs are refused, not read" {
    const a = testing.allocator;
    try testing.expectError(error.NotBmp, decodeBmp(a, "not a bmp at all, not a bmp at all, not a bmp at all, not a bmp"));
    const good = try makeBmp(a, 2, 2, 8, &.{0}, &.{ 0, 0, 0, 0, 0, 0, 0, 0 });
    defer a.free(good);
    try testing.expectError(error.Truncated, decodeBmp(a, good[0 .. good.len - 1]));
    const rle = try a.dupe(u8, good);
    defer a.free(rle);
    rle[30] = 1;
    try testing.expectError(error.Unsupported, decodeBmp(a, rle));
    const bits16 = try a.dupe(u8, good);
    defer a.free(bits16);
    bits16[28] = 16;
    try testing.expectError(error.Unsupported, decodeBmp(a, bits16));
    const huge = try a.dupe(u8, good);
    defer a.free(huge);
    std.mem.writeInt(i32, huge[18..22], 100000, .little);
    try testing.expectError(error.TooBig, decodeBmp(a, huge));
}

const TestBackend = struct {
    flushed_lo: u32 = 0,
    flushed_hi: u32 = 0,
    flushes: usize = 0,
    keys: []const Key = &.{},
    next: usize = 0,

    fn backend(self: *TestBackend) Backend {
        return .{ .ctx = self, .flush = flush, .getKey = getKey };
    }
    fn flush(ctx: *anyopaque, _: []const u32, y0: u32, y1: u32) void {
        const self: *TestBackend = @ptrCast(@alignCast(ctx));
        self.flushed_lo = y0;
        self.flushed_hi = y1;
        self.flushes += 1;
    }
    fn getKey(ctx: *anyopaque, _: ?u32) Key {
        const self: *TestBackend = @ptrCast(@alignCast(ctx));
        defer self.next += 1;
        return self.keys[self.next];
    }
};

test "text is drawn in the font over the picture, and only changed rows are flushed" {
    var tb = TestBackend{};
    var s = try Screen.init(testing.allocator, tb.backend(), null);
    defer s.deinit();
    // The picture: everything 0x123456.
    @memset(s.picture, 0x123456);
    const con = s.console();
    con.clear();
    try testing.expectEqual(@as(u32, 0x123456), s.canvas[0]);
    // 'A'... draw '|' (all strokes in the first column of the glyph vary); just
    // check that some pixel of 'H' is in the foreground and some is opaque bg.
    con.setAttr(0x4F); // white on red
    con.moveTo(2, 3);
    con.puts("H");
    const x = 3 * font.width;
    const y = 2 * font.height;
    var fg: usize = 0;
    var bg: usize = 0;
    for (0..font.height) |gy| for (0..font.width) |gx| {
        const px = s.canvas[(y + gy) * width + x + gx];
        if (px == 0xFFFFFF) fg += 1;
        if (px == 0xAA0000) bg += 1;
    };
    try testing.expect(fg > 8 and bg > 40 and fg + bg == font.width * font.height);
    // The cursor moved on.
    try testing.expectEqual(@as(u16, 4), s.col);
    // A key flushes the full screen once, then only what changed.
    tb.keys = &.{ .enter, .enter };
    _ = con.getKey(null);
    try testing.expectEqual(@as(u32, height), tb.flushed_hi);
    con.moveTo(10, 0);
    con.puts("x");
    _ = con.getKey(null);
    try testing.expectEqual(@as(u32, 160), tb.flushed_lo);
    try testing.expectEqual(@as(u32, 176), tb.flushed_hi);
    // Nothing changed: nothing flushed.
    tb.keys = &.{.enter};
    tb.next = 0;
    const before = tb.flushes;
    _ = con.getKey(null);
    try testing.expectEqual(before, tb.flushes);
}

test "entries are laid out by bmp-table, the selected one in the highlight colours" {
    var cfg = try config.parse(testing.allocator,
        \\bmp-table = 11,3,2,2,20
        \\bmp-colors = 1,,,2,3
        \\image = /a
        \\label = one
        \\image = /b
        \\label = two
        \\image = /c
        \\label = three
        \\
    , null);
    defer cfg.deinit();
    var tb = TestBackend{};
    var s = try Screen.init(testing.allocator, tb.backend(), null);
    defer s.deinit();
    // A palette: index 1 red, 2 green, 3 blue.
    s.palette[1] = 0xFF0000;
    s.palette[2] = 0x00FF00;
    s.palette[3] = 0x0000FF;
    s.palette_len = 4;
    s.console().clear();
    s.drawEntries(&cfg, 1);
    // Entry 0 at (80, 32), entry 1 below it, entry 2 in the next column.
    const count = struct {
        fn of(sc: *const Screen, x: u32, y: u32, w: u32, colour: u32) usize {
            var n: usize = 0;
            for (0..16) |gy| for (0..w) |gx| {
                if (sc.canvas[(y + gy) * width + x + gx] == colour) n += 1;
            };
            return n;
        }
    }.of;
    try testing.expect(count(&s, 80, 32, 40, 0xFF0000) > 10); // "one", normal: red text
    try testing.expect(count(&s, 80, 48, 40, 0x0000FF) > 100); // "two", selected: blue background
    try testing.expect(count(&s, 80, 48, 40, 0x00FF00) > 10); // ... green text
    try testing.expect(count(&s, 80 + 160, 32, 56, 0xFF0000) > 10); // "three" in column 2
    // The text has a transparent background: the picture (black) shows.
    try testing.expectEqual(@as(u32, 0), s.canvas[32 * width + 80]);
}

test "the timer is drawn only with bmp-timer, and none turns it off" {
    var tb = TestBackend{};
    var s = try Screen.init(testing.allocator, tb.backend(), null);
    defer s.deinit();
    var plain = try config.parse(testing.allocator, "image = /a\nlabel = a\n", null);
    defer plain.deinit();
    s.console().clear();
    s.drawTimer(&plain, 5);
    try testing.expectEqual(@as(u32, height), s.dirty_hi); // only the clear
    s.flush();
    var timed = try config.parse(testing.allocator, "bmp-timer = 60p,400p,,\nimage = /a\nlabel = a\n", null);
    defer timed.deinit();
    s.drawTimer(&timed, 5);
    try testing.expectEqual(@as(u32, 400), s.dirty_lo);
}

test "scaling repeats each pixel across and down" {
    var canvas: [width * height]u32 = @splat(0);
    canvas[0] = 1;
    canvas[1] = 2;
    canvas[width] = 3;
    var out: [width * 2 * 2 * 2]u32 = undefined;
    scaleRows(&out, &canvas, 0, 2, 2);
    try testing.expectEqualSlices(u32, &.{ 1, 1, 2, 2 }, out[0..4]);
    try testing.expectEqualSlices(u32, &.{ 1, 1, 2, 2 }, out[width * 2 ..][0..4]);
    try testing.expectEqualSlices(u32, &.{ 3, 3, 0, 0 }, out[width * 4 ..][0..4]);
    try testing.expectEqual(@as(u32, 2), scaleFor(1920, 1080));
    try testing.expectEqual(@as(u32, 1), scaleFor(800, 600));
    try testing.expectEqual(@as(u32, 0), scaleFor(640, 400));
}
