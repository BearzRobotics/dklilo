//! The boot menu: a list of entries with a countdown to the default, and a
//! command-line editor. It only talks to a `Console`, so the same code runs
//! on BIOS, UEFI and in tests.
//!
//! Keys: Up/Down choose, Enter boots, `e` edits the command line (needs the
//! password if one is configured and the entry is `restricted`), `m` boots a
//! kernel by hand (needs the password if one is configured), any key stops the
//! countdown.
//!
//! With Secure Boot on, `e` and `m` always need the password, and without a
//! `password` line neither can be used at all.

const std = @import("std");
const config = @import("config.zig");
const password = @import("password.zig");
const console = @import("console.zig");
const gfx = @import("gfx.zig");
const Console = console.Console;
const Key = console.Key;

/// The headings of the two screens. `dklilo install-uefi` also looks for
/// them to recognise an installed loader, so changing one stops it from
/// recognising loaders already installed.
pub const title = "dklilo boot menu";
pub const manual_title = "dklilo: no usable configuration";

pub const Choice = struct {
    index: usize,
    /// Kernel command line (empty for chainload entries); lives in the
    /// buffer passed to `run`.
    cmdline: []const u8,
};

/// The room the loaders have for a command line: what x86 and AArch64 kernels
/// take (their `COMMAND_LINE_SIZE` of 2048, less the terminating zero).
pub const max_cmdline = 2047;

/// Builds the default kernel command line for an entry: `root=`, `ro` or
/// `rw`, `vga=`, `ramdisk_size=`, `append`, `addappend`, then (for a loopback
/// ISO entry) `iso-scan/filename=` with the path of the ISO file, which
/// distribution initramfs scripts understand. With `literal`, that text takes
/// the place of everything but the ISO path.
pub fn buildCmdline(entry: config.Entry, buf: []u8) []const u8 {
    if (entry.kind != .linux) return buf[0..0];
    var n: usize = 0;
    const iso_path: ?[]const u8 = if (entry.iso) |i| config.specPath(i) else null;
    var ramdisk: [32]u8 = undefined;
    var parts: [10]?[]const u8 = @splat(null);
    if (entry.literal) |l| {
        parts[0] = l;
    } else {
        if (entry.root) |r| {
            parts[0] = "root=";
            parts[1] = r;
        }
        if (entry.read_only) |ro| parts[2] = if (ro) "ro" else "rw";
        if (entry.vga) |v| {
            parts[3] = "vga=";
            parts[4] = v;
        }
        if (entry.ramdisk_kib) |k| {
            if (k > 0) parts[5] = std.fmt.bufPrint(&ramdisk, "ramdisk_size={d}", .{k}) catch null;
        }
        parts[6] = entry.append;
        parts[7] = entry.addappend;
    }
    if (iso_path) |p| {
        parts[8] = "iso-scan/filename=";
        parts[9] = p;
    }
    // Words are separated by a space; "root=" and "vga=" join their value.
    var need_space = false;
    var glue = false;
    for (parts) |maybe| if (maybe) |p| {
        if (p.len == 0) continue;
        if (need_space and !glue and n < buf.len) {
            buf[n] = ' ';
            n += 1;
        }
        const take = @min(p.len, buf.len - n);
        @memcpy(buf[n..][0..take], p[0..take]);
        n += take;
        need_space = true;
        glue = p[p.len - 1] == '=';
    };
    return buf[0..n];
}

/// What the user, or the countdown, asked for.
pub const Result = union(enum) {
    boot: Choice,
    /// Ask for a kernel path and command line (`manualPrompt`). Any password
    /// has already been given.
    manual,
};

/// The longest password that can be typed.
const max_password = 256;
/// How long "Access denied" stays up before another try, in 100 ms steps.
const denied_ticks = 15;
/// How long the longer message about Secure Boot stays up, in the same steps.
const locked_ticks = 30;
pub const locked_message = "Secure Boot is on: this needs a password (none is set).";

pub const EditResult = enum { accepted, cancelled };

/// An editor for one line of text, starting at (row, col). `buf[0..len.*]` is
/// the initial text and the result. With `mask`, characters are shown as `*`
/// (password entry).
///
/// With `rows` of 1 the text scrolls sideways. With more, it wraps onto the
/// rows below, from column 0, and scrolls by whole rows once it fills them.
///
/// Only what a key changed is drawn again: on a serial line, redrawing a long
/// command line for every key would be slow enough to lose typed characters.
pub fn editLine(con: Console, row: u16, col: u16, rows: u16, buf: []u8, len: *usize, mask: bool) EditResult {
    var cursor = len.*;
    const size = con.size();
    // The last column is left alone: writing there can scroll the screen.
    const width: usize = @max(1, size.cols -| 1);
    const first_col: usize = @min(col, width - 1);
    const height: usize = @max(1, @min(rows, size.rows -| row));
    // The text and the cursor after it lie on a grid `width` cells wide, the
    // first of them at `first_col`. `cells` of it are on screen, from `top`.
    const cells: usize = if (height == 1) width - first_col else height * width;
    var top: usize = if (height == 1) first_col else 0;
    // The first character to draw again, and how many were last drawn.
    var dirty: ?usize = 0;
    var drawn: usize = 0;
    while (true) {
        // Keep the cursor on screen: sideways by single cells, or by rows.
        const at = first_col + cursor;
        const old_top = top;
        if (height == 1) {
            top = @max(first_col, (at + 1) -| cells);
        } else {
            if (at < top) top = at - at % width;
            if (at >= top + cells) top = at - at % width + width - cells;
        }
        if (top != old_top) {
            dirty = 0;
            // Everything on screen may hold old text.
            drawn = buf.len;
        }
        if (dirty) |from| {
            // Through the end of the text, and over what was left of a longer one.
            const end = first_col + @max(len.*, drawn);
            var cell = @max(first_col + from, top);
            var placed = false;
            while (cell < end and cell < top + cells) : (cell += 1) {
                const place = cellPlace(cell, top, first_col, width, height);
                if (!placed or place.col == 0) {
                    con.moveTo(@intCast(row + place.row), @intCast(place.col));
                    placed = true;
                }
                const i = cell - first_col;
                con.puts(if (i >= len.*) " " else if (mask) "*" else buf[i .. i + 1]);
            }
            drawn = len.*;
            dirty = null;
        }
        const place = cellPlace(at, top, first_col, width, height);
        con.moveTo(@intCast(row + place.row), @intCast(place.col));

        switch (con.getKey(null)) {
            .enter => return .accepted,
            .esc => return .cancelled,
            .left => cursor -|= 1,
            .right => cursor = @min(cursor + 1, len.*),
            .up => if (height > 1) {
                cursor -|= width;
            },
            .down => if (height > 1) {
                cursor = @min(cursor + width, len.*);
            },
            .home => cursor = 0,
            .end => cursor = len.*,
            .backspace => if (cursor > 0) {
                std.mem.copyForwards(u8, buf[cursor - 1 .. len.* - 1], buf[cursor..len.*]);
                cursor -= 1;
                len.* -= 1;
                dirty = cursor;
            },
            .delete => if (cursor < len.*) {
                std.mem.copyForwards(u8, buf[cursor .. len.* - 1], buf[cursor + 1 .. len.*]);
                len.* -= 1;
                dirty = cursor;
            },
            .char => |c| if (len.* < buf.len) {
                std.mem.copyBackwards(u8, buf[cursor + 1 .. len.* + 1], buf[cursor..len.*]);
                buf[cursor] = c;
                dirty = cursor;
                cursor += 1;
                len.* += 1;
            },
            else => {},
        }
    }
}

/// Where a cell of the editor's grid is, counted from the editor's first row.
/// One row shows the cells from `top` on, starting at `first_col`.
fn cellPlace(cell: usize, top: usize, first_col: usize, width: usize, height: usize) struct { row: usize, col: usize } {
    if (height == 1) return .{ .row = 0, .col = first_col + (cell - top) };
    return .{ .row = (cell - top) / width, .col = cell % width };
}

/// Enough rows for any command line; `editLine` stops at the screen's edge.
const many_rows = std.math.maxInt(u16);

/// Screen rows the menu needs besides the entries: the title and a blank, then
/// a blank, the key help, the countdown, a blank and two rows for questions.
const rows_around_list = 8;

/// Where the menu is on the screen: below `message`'s lines, which are shown
/// as far as there is room for them.
const View = struct {
    /// The rows above the title (0 with no message).
    top: u16 = 0,
    message: []const u8 = "",
    /// With a graphics menu: the screen the entries are drawn on, and the
    /// row (over the picture) where questions are asked.
    gfx: ?*gfx.Screen = null,
    prompt_row: u16 = 0,
};

/// Fits `message` above the menu: as many of its lines as leave room for the
/// menu itself (with at least four entries, if there are that many).
fn viewFor(con: Console, cfg: *const config.Config, message: []const u8) View {
    const body = std.mem.trimEnd(u8, message, "\r\n");
    if (body.len == 0) return .{};
    const rows = con.size().rows;
    const need: u16 = rows_around_list + 1 + @as(u16, @intCast(@min(cfg.entries.len, 4)));
    const room = rows -| need;
    const lines: u16 = @intCast(@min(std.mem.count(u8, body, "\n") + 1, std.math.maxInt(u16)));
    const shown = @min(lines, room);
    if (shown == 0) return .{};
    return .{ .top = shown + 1, .message = body };
}

/// How many entries are on screen at once.
fn listRows(con: Console, cfg: *const config.Config, v: View) usize {
    return @max(1, @min(cfg.entries.len, con.size().rows -| (rows_around_list + v.top)));
}

/// Writes one line of the message: tabs become spaces, other control
/// characters (and LILO's form feed, which cleared the screen) are dropped,
/// and the line stops at the screen's edge.
fn putMessageLine(con: Console, line: []const u8) void {
    var buf: [128]u8 = undefined;
    var n: usize = 0;
    const width = @min(con.size().cols, buf.len);
    for (line) |c| {
        if (n >= width - 1) break;
        if (c == '\t') {
            buf[n] = ' ';
            n += 1;
        } else if (c >= 0x20 and c < 0x7F) {
            buf[n] = c;
            n += 1;
        }
    }
    con.puts(buf[0..n]);
}

fn attrOf(cfg: *const config.Config, which: enum { text, highlight, title }) ?u8 {
    const sc = cfg.menu_scheme orelse return null;
    return switch (which) {
        .text => sc.text,
        .highlight => sc.highlight,
        .title => sc.title,
    };
}

/// Draws a box with plain ASCII (every console shows it alike) around the
/// entry rows, in the scheme's border colour: only with a `menu-scheme`.
fn drawBorder(con: Console, cfg: *const config.Config, v: View, rows: usize) void {
    const sc = cfg.menu_scheme orelse return;
    var longest: usize = 0;
    for (cfg.entries) |e| longest = @max(longest, e.label.len);
    // Marker, space, label, space; never in the last column (it can scroll).
    const right: usize = @min(longest + 5, @as(usize, con.size().cols) -| 2);
    if (right < 2) return;
    con.setAttr(sc.border);
    var line: [160]u8 = undefined;
    const n = @min(right + 1, line.len);
    @memset(line[0..n], '-');
    line[0] = '+';
    line[n - 1] = '+';
    con.moveTo(@intCast(v.top + 1), 0);
    con.puts(line[0..n]);
    con.moveTo(@intCast(v.top + 2 + rows), 0);
    con.puts(line[0..n]);
    for (0..rows) |r| {
        con.moveTo(@intCast(v.top + 2 + r), 0);
        con.puts("|");
        con.moveTo(@intCast(v.top + 2 + r), @intCast(n - 1));
        con.puts("|");
    }
}

/// The selected entry's colours, or the console's own highlight.
fn highlight(con: Console, cfg: *const config.Config, on: bool) void {
    if (attrOf(cfg, if (on) .highlight else .text)) |a| con.setAttr(a) else con.setHighlight(on);
}

fn draw(con: Console, cfg: *const config.Config, sel: usize, remaining: ?u32, state: State, v: View) void {
    if (v.gfx) |g| {
        con.clear();
        g.drawEntries(cfg, sel);
        if (remaining) |r| g.drawTimer(cfg, seconds(r));
        return;
    }
    if (attrOf(cfg, .text)) |a| con.setAttr(a);
    con.clear();
    var it = std.mem.splitScalar(u8, v.message, '\n');
    var row: u16 = 0;
    while (row + 1 < v.top) : (row += 1) {
        con.moveTo(row, 0);
        putMessageLine(con, it.next() orelse break);
    }
    con.moveTo(v.top, 0);
    if (attrOf(cfg, .title)) |a| con.setAttr(a);
    const width = con.size().cols;
    const heading = cfg.menu_title orelse title;
    con.puts(heading[0..@min(heading.len, width -| 1)]);
    if (state.secure_boot) con.puts(" (Secure Boot)");
    if (state.setup_mode) con.puts(" (Setup Mode)");
    highlight(con, cfg, false);
    // A long list scrolls just enough to keep the selection on screen.
    const rows = listRows(con, cfg, v);
    const first = if (sel < rows) 0 else sel - rows + 1;
    drawBorder(con, cfg, v, rows);
    highlight(con, cfg, false);
    for (cfg.entries[first..][0..rows], first.., 0..) |e, i, r| {
        con.moveTo(@intCast(v.top + 2 + r), if (cfg.menu_scheme != null) 1 else 0);
        con.puts(if (r == 0 and first > 0) "^" else if (r == rows - 1 and i + 1 < cfg.entries.len) "v" else " ");
        con.moveTo(@intCast(v.top + 2 + r), 2);
        highlight(con, cfg, i == sel);
        con.puts(" ");
        con.puts(e.label);
        con.puts(" ");
        highlight(con, cfg, false);
    }
    con.moveTo(@intCast(v.top + 3 + rows), 0);
    con.puts("Up/Down: choose  Enter: boot  e: edit command line  m: boot by hand");
    if (remaining) |r| drawCountdown(con, cfg, r, v);
}

/// Rewrites only the countdown line, so the menu doesn't flicker while the
/// timer runs.
fn drawCountdown(con: Console, cfg: *const config.Config, remaining: u32, v: View) void {
    if (v.gfx) |g| return g.drawTimer(cfg, seconds(remaining));
    con.moveTo(@intCast(v.top + 4 + listRows(con, cfg, v)), 0);
    var b: [48]u8 = undefined;
    const s = std.fmt.bufPrint(&b, "Booting in {d} s (any key stops)   ", .{seconds(remaining)}) catch "";
    con.puts(s);
}

/// Tenths of a second as whole seconds, rounded up.
fn seconds(tenths: u32) u32 {
    return tenths / 10 + @intFromBool(tenths % 10 != 0);
}

/// How things stand when the menu is shown.
pub const State = struct {
    /// A boot has failed or returned (see `run`).
    after_failure: bool = false,
    /// UEFI Secure Boot is on: nothing may be typed without the password.
    secure_boot: bool = false,
    /// The firmware is in UEFI Setup Mode; shown, and changes nothing else.
    setup_mode: bool = false,
    /// The text of `message`, shown above the menu.
    message: []const u8 = "",
    /// Draw the menu on this picture (`bitmap`) instead of as text; `run`'s
    /// console must be this screen's.
    gfx: ?*gfx.Screen = null,
};

/// Shows the menu and returns what to do, or null if there are no entries
/// (the caller then offers a manual prompt).
///
/// After a boot has failed, set `after_failure`: the menu is then always
/// shown and nothing boots until a key says so. Otherwise a configuration that
/// boots at once would retry the same entry for ever.
pub fn run(con: Console, cfg: *const config.Config, cmd_buf: []u8, state: State) ?Result {
    const result = runMenu(con, cfg, cmd_buf, state);
    // Hand the screen back in its own colours.
    if (cfg.menu_scheme != null) con.setAttr(0x07);
    return result;
}

fn runMenu(con: Console, cfg: *const config.Config, cmd_buf: []u8, state: State) ?Result {
    var v = viewFor(con, cfg, state.message);
    if (state.gfx) |g| v = .{ .gfx = g, .prompt_row = gfx.rows - 3 };
    const after_failure = state.after_failure;
    if (cfg.entries.len == 0) return null;
    var sel = cfg.defaultIndex();

    // Boot at once when nothing asks us to wait.
    const immediate = (cfg.timeout orelse 1) == 0 or (cfg.entries.len == 1 and !cfg.prompt and cfg.timeout != null);
    if (immediate and !after_failure and !bootGuarded(cfg, sel)) return boot(cfg, sel, cmd_buf);

    var remaining: ?u32 = if (after_failure) null else cfg.timeout; // tenths of a second
    var full = true; // redraw everything, or just the countdown line
    while (true) {
        if (full) draw(con, cfg, sel, remaining, state, v);
        const key = con.getKey(if (remaining != null) 100 else null);
        switch (key) {
            .timeout => {
                const r = remaining.?;
                if (r <= 1) {
                    if (guardedBoot(con, cfg, sel, v)) return boot(cfg, sel, cmd_buf);
                    remaining = null;
                    full = true;
                    continue;
                }
                remaining = r - 1;
                full = false;
                // Touch the screen only when the displayed second changes.
                if (seconds(r - 1) != seconds(r)) drawCountdown(con, cfg, r - 1, v);
                continue;
            },
            else => {
                // `unattended`: a typed character, or line noise, only
                // starts the countdown again.
                if (cfg.unattended and remaining != null and (key == .char or key == .other)) {
                    remaining = cfg.timeout;
                    full = false;
                    continue;
                }
                remaining = null;
                full = true;
            },
        }
        switch (key) {
            .up => sel = if (sel == 0) cfg.entries.len - 1 else sel - 1,
            .down => sel = (sel + 1) % cfg.entries.len,
            .enter => if (guardedBoot(con, cfg, sel, v)) return boot(cfg, sel, cmd_buf),
            .char => |c| if (cfg.single_key and c != 'e' and c != 'm' and singleKeyEntry(cfg, c) != null) {
                sel = singleKeyEntry(cfg, c).?;
                if (guardedBoot(con, cfg, sel, v)) return boot(cfg, sel, cmd_buf);
            } else if (c == 'e' and cfg.entries[sel].kind == .linux) {
                const hash = passwordFor(cfg, sel);
                const guarded = state.secure_boot or (hash != null and cfg.entries[sel].restricted);
                if (!guarded or unlock(con, cfg, hash, v)) {
                    if (edit(con, cfg, sel, cmd_buf)) |line| return .{ .boot = .{ .index = sel, .cmdline = line } };
                }
            } else if (c == 'm') {
                const guarded = state.secure_boot or cfg.password != null;
                if (!guarded or unlock(con, cfg, cfg.password, v)) return .manual;
            },
            else => {},
        }
    }
}

/// The hash that guards entry `sel`: its own, else the global one.
fn passwordFor(cfg: *const config.Config, sel: usize) ?[]const u8 {
    return cfg.entries[sel].password orelse cfg.password;
}

/// Whether booting the entry as written asks for its password (`mandatory`).
fn bootGuarded(cfg: *const config.Config, sel: usize) bool {
    return cfg.entries[sel].mandatory and passwordFor(cfg, sel) != null;
}

/// Asks for the password if the entry needs one to boot. False: it was wrong.
fn guardedBoot(con: Console, cfg: *const config.Config, sel: usize, v: View) bool {
    if (!bootGuarded(cfg, sel)) return true;
    return unlock(con, cfg, passwordFor(cfg, sel), v);
}

/// The one entry whose label starts with `c` (ignoring case), if there is
/// exactly one: what `single-key` selects.
fn singleKeyEntry(cfg: *const config.Config, c: u8) ?usize {
    var found: ?usize = null;
    for (cfg.entries, 0..) |e, i| {
        if (e.label.len == 0 or std.ascii.toLower(e.label[0]) != std.ascii.toLower(c)) continue;
        if (found != null) return null;
        found = i;
    }
    return found;
}

fn boot(cfg: *const config.Config, sel: usize, cmd_buf: []u8) Result {
    return .{ .boot = .{ .index = sel, .cmdline = buildCmdline(cfg.entries[sel], cmd_buf) } };
}

/// The screen row below the menu where questions are asked.
fn promptRow(con: Console, cfg: *const config.Config, v: View) u16 {
    if (v.gfx != null) return v.prompt_row;
    return @intCast(v.top + 6 + listRows(con, cfg, v));
}

/// Asks for the password. A wrong one is followed by a pause that typing
/// cannot cut short.
fn askPassword(con: Console, hash: ?[]const u8, row: u16) bool {
    var pw: [max_password]u8 = undefined;
    defer std.crypto.secureZero(u8, &pw);
    var pw_len: usize = 0;
    con.moveTo(row, 0);
    con.puts("Password: ");
    const r = editLine(con, row, 10, 1, &pw, &pw_len, true);
    if (r == .accepted) {
        con.moveTo(row + 1, 0);
        con.puts("Checking...");
        // No password at all means there is nothing to get wrong.
        if (password.matches(hash orelse return true, pw[0..pw_len])) return true;
    }
    con.moveTo(row + 1, 0);
    con.puts("Access denied.");
    pause(con, denied_ticks);
    return false;
}

/// Leaves a message up for `ticks` steps of 100 ms. Keys pressed meanwhile are
/// read and thrown away.
fn pause(con: Console, ticks: u32) void {
    var n: u32 = 0;
    while (n < ticks) {
        if (con.getKey(100) == .timeout) n += 1;
    }
}

/// For something that needs the password: asks for it, or if none is
/// configured (which only Secure Boot makes a reason to be here), says so.
fn unlock(con: Console, cfg: *const config.Config, hash: ?[]const u8, v: View) bool {
    const row = promptRow(con, cfg, v);
    if (hash != null) return askPassword(con, hash, row);
    con.moveTo(row, 0);
    con.puts(locked_message);
    pause(con, locked_ticks);
    return false;
}

/// Whether to offer booting by hand where there is no menu to ask from: with
/// no usable configuration (`cfg` null), or one without entries. Without
/// Secure Boot, always. With it, only after the configuration's password.
pub fn unlockWithoutMenu(con: Console, cfg: ?*const config.Config, secure_boot: bool) bool {
    if (!secure_boot) return true;
    const c = cfg orelse return false;
    if (c.password == null) return false;
    con.clear();
    return askPassword(con, c.password, 0);
}

/// Edits the entry's command line (any password has been given). Returns the
/// final line, or null if the user cancelled and wants the menu back.
fn edit(con: Console, cfg: *const config.Config, sel: usize, cmd_buf: []u8) ?[]const u8 {
    const entry = cfg.entries[sel];

    const initial = buildCmdline(entry, cmd_buf);
    var len = initial.len;
    // The editor gets the whole screen, so that a long line can be seen.
    con.clear();
    con.moveTo(0, 0);
    con.puts("Command line for ");
    con.puts(entry.label);
    con.moveTo(1, 0);
    con.puts("(Enter boots, Esc goes back)");
    return switch (editLine(con, 3, 0, many_rows, cmd_buf, &len, false)) {
        .accepted => cmd_buf[0..len],
        .cancelled => null,
    };
}

/// Why the manual prompt is shown, which decides its heading.
pub const ManualReason = enum { no_config, chosen };

/// Asks for a kernel path and command line by hand: when there is no usable
/// configuration, so a broken one never leaves the machine unbootable, or from
/// the menu. Writes "path" and "cmdline" into the buffers and returns their
/// lengths, or null if the user pressed Esc.
pub fn manualPrompt(con: Console, reason: ManualReason, path_buf: []u8, cmd_buf: []u8) ?struct { path: []const u8, cmdline: []const u8 } {
    con.clear();
    con.moveTo(0, 0);
    con.puts(switch (reason) {
        .no_config => manual_title ++ ". Boot by hand.",
        .chosen => "Boot by hand. (Esc goes back)",
    });
    con.moveTo(2, 0);
    con.puts("Kernel path:  ");
    var plen: usize = 0;
    if (editLine(con, 2, 14, 1, path_buf, &plen, false) == .cancelled) return null;
    con.moveTo(3, 0);
    con.puts("Command line: ");
    var clen: usize = 0;
    if (editLine(con, 3, 14, many_rows, cmd_buf, &clen, false) == .cancelled) return null;
    return .{ .path = path_buf[0..plen], .cmdline = cmd_buf[0..clen] };
}

// ---- tests -----------------------------------------------------------------

const testing = std.testing;

/// A console that plays back a key script and records what was written.
const FakeConsole = struct {
    keys: []const Key,
    next: usize = 0,
    /// Timeouts requested from getKey, to check the countdown cadence.
    timeouts_seen: usize = 0,
    text: [4096]u8 = undefined,
    text_len: usize = 0,
    /// The lowest row anything was written to.
    max_row: u16 = 0,
    attrs_set: usize = 0,
    last_attr: u8 = 0x07,

    const vt = Console.VTable{
        .clear = clear,
        .moveTo = moveTo,
        .setHighlight = setHighlight,
        .setAttr = setAttr,
        .puts = puts,
        .getKey = getKey,
        .size = size,
    };
    fn con(self: *FakeConsole) Console {
        return .{ .ctx = self, .vtable = &vt };
    }
    fn me(ctx: *anyopaque) *FakeConsole {
        return @ptrCast(@alignCast(ctx));
    }
    fn clear(_: *anyopaque) void {}
    fn moveTo(ctx: *anyopaque, row: u16, _: u16) void {
        const f = me(ctx);
        f.max_row = @max(f.max_row, row);
    }
    fn setHighlight(_: *anyopaque, _: bool) void {}
    fn setAttr(ctx: *anyopaque, a: u8) void {
        me(ctx).attrs_set += 1;
        me(ctx).last_attr = a;
    }
    fn puts(ctx: *anyopaque, s: []const u8) void {
        const f = me(ctx);
        const n = @min(s.len, f.text.len - f.text_len);
        @memcpy(f.text[f.text_len..][0..n], s[0..n]);
        f.text_len += n;
    }
    fn getKey(ctx: *anyopaque, timeout_ms: ?u32) Key {
        const f = me(ctx);
        if (f.next >= f.keys.len) {
            // Script exhausted: a timeout lets the countdown finish; a blocking
            // read would hang forever, so fail loudly.
            if (timeout_ms == null) @panic("test script ran out of keys");
            f.timeouts_seen += 1;
            return .timeout;
        }
        const k = f.keys[f.next];
        f.next += 1;
        return k;
    }
    fn size(_: *anyopaque) console.Size {
        return .{ .rows = 25, .cols = 80 };
    }
};

fn keysOf(comptime s: []const u8) [s.len]Key {
    var out: [s.len]Key = undefined;
    for (s, 0..) |c, i| out[i] = .{ .char = c };
    return out;
}

const sample =
    \\timeout = 30
    \\default = b
    \\image = /boot/a
    \\  label = a
    \\  root = PARTUUID=x
    \\  append = "ro quiet"
    \\image = /boot/b
    \\  label = b
    \\  append = "single"
    \\other = windows
    \\  label = w
;

test "the command line puts root, ro, vga, ramdisk, append, addappend in order" {
    var cfg = try config.parse(testing.allocator, "image = /k\nroot = /dev/x\nread-only\nvga = ext\nramdisk = 8k\nappend = \"quiet\"\naddappend = \"debug\"\n", null);
    defer cfg.deinit();
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("root=/dev/x ro vga=ext ramdisk_size=8 quiet debug", buildCmdline(cfg.entries[0], &buf));
}

test "literal replaces everything but the ISO path" {
    var cfg = try config.parse(testing.allocator, "image = /k\nroot = /dev/x\nappend = \"quiet\"\nliteral = \"single\"\niso = /i.iso\n", null);
    defer cfg.deinit();
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("single iso-scan/filename=/i.iso", buildCmdline(cfg.entries[0], &buf));
}

test "countdown boots the default after the timeout" {
    var cfg = try config.parse(testing.allocator, sample, null);
    defer cfg.deinit();
    var f = FakeConsole{ .keys = &.{} };
    var buf: [256]u8 = undefined;
    const c = run(f.con(), &cfg, &buf, .{}).?.boot;
    try testing.expectEqual(@as(usize, 1), c.index);
    try testing.expectEqualStrings("single", c.cmdline);
    try testing.expectEqual(@as(usize, 30), f.timeouts_seen + 0); // 3 s at 100 ms ticks
}

test "any key stops the countdown; arrows choose; enter boots" {
    var cfg = try config.parse(testing.allocator, sample, null);
    defer cfg.deinit();
    var f = FakeConsole{ .keys = &.{ .up, .up, .enter } };
    var buf: [256]u8 = undefined;
    const c = run(f.con(), &cfg, &buf, .{}).?.boot;
    try testing.expectEqual(@as(usize, 2), c.index); // b -> a -> wraps to w
    try testing.expectEqualStrings("", c.cmdline);
}

test "timeout 0 boots immediately without drawing" {
    var cfg = try config.parse(testing.allocator, "timeout = 0\nimage = /k\nroot = /dev/x\n", null);
    defer cfg.deinit();
    var f = FakeConsole{ .keys = &.{} };
    var buf: [256]u8 = undefined;
    const c = run(f.con(), &cfg, &buf, .{}).?.boot;
    try testing.expectEqualStrings("root=/dev/x", c.cmdline);
    try testing.expectEqual(@as(usize, 0), f.text_len);
}

test "editing the command line" {
    var cfg = try config.parse(testing.allocator, sample, null);
    defer cfg.deinit();
    // Select a, edit: Home, delete 'r','o' (root=...), type a prefix, End, add " debug".
    const typed = keysOf(" debug");
    const keys = [_]Key{ .up, .{ .char = 'e' }, .home, .delete, .delete, .{ .char = 'X' }, .end } ++ typed ++ [_]Key{.enter};
    var f = FakeConsole{ .keys = &keys };
    var buf: [256]u8 = undefined;
    const c = run(f.con(), &cfg, &buf, .{}).?.boot;
    try testing.expectEqual(@as(usize, 0), c.index);
    try testing.expectEqualStrings("Xot=PARTUUID=x ro quiet debug", c.cmdline);
}

test "backspace, left/right and Esc going back to the menu" {
    var cfg = try config.parse(testing.allocator, sample, null);
    defer cfg.deinit();
    const keys = [_]Key{ .{ .char = 'e' }, .backspace, .backspace, .left, .left, .right, .esc, .enter };
    var f = FakeConsole{ .keys = &keys };
    var buf: [256]u8 = undefined;
    const c = run(f.con(), &cfg, &buf, .{}).?.boot;
    // Esc discarded the edit; Enter then boots b with its unedited line.
    try testing.expectEqual(@as(usize, 1), c.index);
    try testing.expectEqualStrings("single", c.cmdline);
}

test "a salted password unlocks the editor" {
    var out: [password.max_len]u8 = undefined;
    const hash = try password.format(&out, "open sesame", "0123456789abcdef", 10);
    var text: [256]u8 = undefined;
    var cfg = try config.parse(testing.allocator, try std.fmt.bufPrint(&text, "password = {s}\nimage = /k\nroot = /dev/x\nrestricted\n", .{hash}), null);
    defer cfg.deinit();
    const keys = [_]Key{.{ .char = 'e' }} ++ keysOf("open sesame") ++ [_]Key{.enter} ++ keysOf("!") ++ [_]Key{.enter};
    var f = FakeConsole{ .keys = &keys };
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("root=/dev/x!", run(f.con(), &cfg, &buf, .{}).?.boot.cmdline);
}

test "restricted entries ask for the password" {
    const pw_hash = "5e884898da28047151d0e56f8dc6292773603d0d6aabbdd62a11ef721d1542d8"; // "password"
    const text = "password = " ++ pw_hash ++ "\nimage = /k\nlabel = k\nroot = /dev/x\nrestricted\n";
    var cfg = try config.parse(testing.allocator, text, null);
    defer cfg.deinit();
    var buf: [256]u8 = undefined;

    // Wrong password: back to the menu, then Enter boots with the stock line.
    const bad = [_]Key{.{ .char = 'e' }} ++ keysOf("nope") ++ [_]Key{.enter} ++ @as([denied_ticks]Key, @splat(.timeout)) ++ [_]Key{.enter};
    var f1 = FakeConsole{ .keys = &bad };
    const c1 = run(f1.con(), &cfg, &buf, .{}).?.boot;
    try testing.expectEqualStrings("root=/dev/x", c1.cmdline);
    // The typed password is never echoed.
    try testing.expect(std.mem.indexOf(u8, f1.text[0..f1.text_len], "nope") == null);

    // Right password: the editor opens.
    const good = [_]Key{.{ .char = 'e' }} ++ keysOf("password") ++ [_]Key{.enter} ++ keysOf("!") ++ [_]Key{.enter};
    var f2 = FakeConsole{ .keys = &good };
    const c2 = run(f2.con(), &cfg, &buf, .{}).?.boot;
    try testing.expectEqualStrings("root=/dev/x!", c2.cmdline);
}

test "a mandatory entry asks for the password to boot, also when the countdown ends" {
    const pw_hash = "5e884898da28047151d0e56f8dc6292773603d0d6aabbdd62a11ef721d1542d8"; // "password"
    const text = "password = " ++ pw_hash ++ "\ntimeout = 20\nimage = /k\nlabel = k\nmandatory\nimage = /o\nlabel = o\nbypass\n";
    var cfg = try config.parse(testing.allocator, text, null);
    defer cfg.deinit();
    var buf: [256]u8 = undefined;
    // The countdown runs out on `k`: the password is asked; the right one boots.
    const keys = @as([20]Key, @splat(.timeout)) ++ keysOf("password") ++ [_]Key{.enter};
    var f = FakeConsole{ .keys = &keys };
    try testing.expectEqual(@as(usize, 0), run(f.con(), &cfg, &buf, .{}).?.boot.index);
    try testing.expect(std.mem.indexOf(u8, f.text[0..f.text_len], "Password:") != null);
    // A wrong one does not boot; Down and Enter then boot the bypass entry
    // without asking.
    const bad = [_]Key{.enter} ++ keysOf("no") ++ [_]Key{.enter} ++ @as([denied_ticks]Key, @splat(.timeout)) ++ [_]Key{ .down, .enter };
    var f2 = FakeConsole{ .keys = &bad };
    try testing.expectEqual(@as(usize, 1), run(f2.con(), &cfg, &buf, .{}).?.boot.index);
}

test "an entry's own password guards it; the global one guards the rest" {
    const own = "5e884898da28047151d0e56f8dc6292773603d0d6aabbdd62a11ef721d1542d8"; // "password"
    const other = "2bb80d537b1da3e38bd30361aa855686bde0eacd7162fef6a25fe97bf527a25b"; // "secret"
    const text = "password = " ++ other ++ "\nimage = /a\nlabel = a\nmandatory\npassword = " ++ own ++ "\nimage = /b\nlabel = b\nmandatory\n";
    var cfg = try config.parse(testing.allocator, text, null);
    defer cfg.deinit();
    var buf: [256]u8 = undefined;
    const ka = keysOf("password") ++ [_]Key{.enter};
    var fa = FakeConsole{ .keys = &([_]Key{.enter} ++ ka) };
    try testing.expectEqual(@as(usize, 0), run(fa.con(), &cfg, &buf, .{ .after_failure = true }).?.boot.index);
    const kb = [_]Key{.down} ++ [_]Key{.enter} ++ keysOf("secret") ++ [_]Key{.enter};
    var fb = FakeConsole{ .keys = &kb };
    try testing.expectEqual(@as(usize, 1), run(fb.con(), &cfg, &buf, .{ .after_failure = true }).?.boot.index);
}

test "single-key boots the entry whose label starts with the key" {
    var cfg = try config.parse(testing.allocator, "single-key\nprompt\ntimeout = 600\nimage = /a\nlabel = linux\nimage = /b\nlabel = Windows\nimage = /c\nlabel = lite\n", null);
    defer cfg.deinit();
    var buf: [64]u8 = undefined;
    var f = FakeConsole{ .keys = &[_]Key{.{ .char = 'w' }} };
    try testing.expectEqual(@as(usize, 1), run(f.con(), &cfg, &buf, .{}).?.boot.index);
    // 'l' starts two labels: nothing happens, and Enter boots the default.
    var f2 = FakeConsole{ .keys = &[_]Key{ .{ .char = 'l' }, .enter } };
    try testing.expectEqual(@as(usize, 0), run(f2.con(), &cfg, &buf, .{}).?.boot.index);
}

test "unattended: noise restarts the countdown, and the default boots" {
    var cfg = try config.parse(testing.allocator, "unattended\ntimeout = 20\ndefault = b\nimage = /a\nlabel = a\nimage = /b\nlabel = b\n", null);
    defer cfg.deinit();
    var buf: [64]u8 = undefined;
    // Ten ticks, noise, the full twenty again (the noise ends it before then
    // if it stopped the countdown): the default still boots.
    const keys = @as([10]Key, @splat(.timeout)) ++ [_]Key{ .{ .char = 'x' }, .other } ++ @as([20]Key, @splat(.timeout));
    var f = FakeConsole{ .keys = &keys };
    try testing.expectEqual(@as(usize, 1), run(f.con(), &cfg, &buf, .{}).?.boot.index);
    try testing.expectEqual(keys.len, f.next);
}

test "a message goes above the menu, a title replaces the name, a scheme sets colours" {
    var cfg = try config.parse(testing.allocator, "menu-title = \"John's Computer\"\nmenu-scheme = Wm\nimage = /k\nlabel = k\n", null);
    defer cfg.deinit();
    var buf: [64]u8 = undefined;
    var f = FakeConsole{ .keys = &[_]Key{.enter} };
    const msg = "Welcome\r\n\x0cTab\there\n";
    _ = run(f.con(), &cfg, &buf, .{ .after_failure = true, .message = msg });
    const shown = f.text[0..f.text_len];
    const w = std.mem.indexOf(u8, shown, "Welcome").?;
    try testing.expect(std.mem.indexOf(u8, shown, "Tab here") != null); // FF dropped, tab a space
    try testing.expect(std.mem.indexOf(u8, shown[w..], "John's Computer") != null); // after the message
    try testing.expect(std.mem.indexOf(u8, shown, "dklilo boot menu") == null);
    // The scheme was used, and the console handed back in its own colours.
    try testing.expect(f.attrs_set > 0);
    try testing.expectEqual(@as(u8, 0x07), f.last_attr);
    // Without a scheme, the console's attributes are left alone.
    var plain = try config.parse(testing.allocator, "image = /k\nlabel = k\n", null);
    defer plain.deinit();
    var f2 = FakeConsole{ .keys = &[_]Key{.enter} };
    _ = run(f2.con(), &plain, &buf, .{ .after_failure = true });
    try testing.expectEqual(@as(usize, 0), f2.attrs_set);
    try testing.expect(std.mem.indexOf(u8, f2.text[0..f2.text_len], "dklilo boot menu") != null);
}

test "a menu-scheme draws a box round the entries, and none without one" {
    var cfg = try config.parse(testing.allocator, "menu-scheme = wr:bw:Yb:Yr\nimage = /a\nlabel = a\nimage = /b\nlabel = bbbb\n", null);
    defer cfg.deinit();
    var buf: [64]u8 = undefined;
    var f = FakeConsole{ .keys = &[_]Key{.enter} };
    _ = run(f.con(), &cfg, &buf, .{});
    const shown = f.text[0..f.text_len];
    try testing.expect(std.mem.indexOf(u8, shown, "+--------+") != null);
    try testing.expect(std.mem.count(u8, shown, "|") >= 4);
    var plain = try config.parse(testing.allocator, "image = /a\nlabel = a\n", null);
    defer plain.deinit();
    var f2 = FakeConsole{ .keys = &[_]Key{.enter} };
    _ = run(f2.con(), &plain, &buf, .{});
    try testing.expect(std.mem.indexOf(u8, f2.text[0..f2.text_len], "+--") == null);
}

test "a graphics menu draws on the picture, asks its questions low on the screen and boots the choice" {
    var cfg = try config.parse(testing.allocator, "bmp-table = 10,5\nbmp-timer = 60p,400p,,0\ntimeout = 100\nimage = /a\nlabel = a\nimage = /b\nlabel = b\n", null);
    defer cfg.deinit();
    const Fake = struct {
        keys: []const Key,
        next: usize = 0,
        shown: usize = 0,
        fn flush(ctx: *anyopaque, _: []const u32, _: u32, _: u32) void {
            const f: *@This() = @ptrCast(@alignCast(ctx));
            f.shown += 1;
        }
        fn getKey(ctx: *anyopaque, _: ?u32) Key {
            const f: *@This() = @ptrCast(@alignCast(ctx));
            defer f.next += 1;
            return f.keys[f.next];
        }
    };
    var fake = Fake{ .keys = &[_]Key{ .timeout, .down, .enter } };
    var screen = try gfx.Screen.init(testing.allocator, .{ .ctx = &fake, .flush = Fake.flush, .getKey = Fake.getKey }, null);
    defer screen.deinit();
    var buf: [64]u8 = undefined;
    const r = run(screen.console(), &cfg, &buf, .{ .gfx = &screen });
    try testing.expectEqual(@as(usize, 1), r.?.boot.index);
    try testing.expect(fake.shown >= 2);
}

test "a long message is cut to leave room for the menu" {
    var cfg = try config.parse(testing.allocator, "image = /k\nlabel = k\n", null);
    defer cfg.deinit();
    var buf: [64]u8 = undefined;
    var f = FakeConsole{ .keys = &[_]Key{.enter} };
    const many = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n";
    _ = run(f.con(), &cfg, &buf, .{ .after_failure = true, .message = many });
    try testing.expect(f.max_row < 25);
    try testing.expect(std.mem.indexOf(u8, f.text[0..f.text_len], "dklilo boot menu") != null);
}

test "a loopback ISO entry tells the kernel where the ISO is" {
    var cfg = try config.parse(testing.allocator, "image = /boot/vmlinuz\n  append = \"quiet\"\n  iso = LABEL=data:/isos/rescue.iso\n", null);
    defer cfg.deinit();
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("quiet iso-scan/filename=/isos/rescue.iso", buildCmdline(cfg.entries[0], &buf));
}

test "no entries means the caller must prompt" {
    var cfg = try config.parse(testing.allocator, "", null);
    defer cfg.deinit();
    var f = FakeConsole{ .keys = &.{} };
    var buf: [8]u8 = undefined;
    try testing.expect(run(f.con(), &cfg, &buf, .{}) == null);
}

test "manual prompt returns what was typed" {
    const keys = keysOf("/vmlinuz") ++ [_]Key{.enter} ++ keysOf("ro") ++ [_]Key{.enter};
    var f = FakeConsole{ .keys = &keys };
    var p: [64]u8 = undefined;
    var c: [64]u8 = undefined;
    const r = manualPrompt(f.con(), .no_config, &p, &c).?;
    try testing.expectEqualStrings("/vmlinuz", r.path);
    try testing.expectEqualStrings("ro", r.cmdline);
}

test "after a failed boot the menu always waits" {
    // Both of these boot at once, until a boot has failed.
    for ([_][]const u8{ "timeout = 0\nimage = /a\nimage = /b\n", "timeout = 50\nimage = /a\n" }) |text| {
        var cfg = try config.parse(testing.allocator, text, null);
        defer cfg.deinit();
        var buf: [256]u8 = undefined;
        var f = FakeConsole{ .keys = &.{.enter} };
        _ = run(f.con(), &cfg, &buf, .{ .after_failure = true }).?.boot;
        try testing.expect(std.mem.indexOf(u8, f.text[0..f.text_len], title) != null);
        try testing.expectEqual(@as(usize, 1), f.next); // a key was waited for,
        try testing.expectEqual(@as(usize, 0), f.timeouts_seen); // with no countdown
    }
}

test "m boots by hand, behind the password if there is one" {
    var buf: [256]u8 = undefined;
    {
        var cfg = try config.parse(testing.allocator, sample, null);
        defer cfg.deinit();
        var f = FakeConsole{ .keys = &.{.{ .char = 'm' }} };
        try testing.expect(run(f.con(), &cfg, &buf, .{}).? == .manual);
    }
    // The password guards it even when no entry is `restricted`.
    const pw_hash = "5e884898da28047151d0e56f8dc6292773603d0d6aabbdd62a11ef721d1542d8"; // "password"
    var cfg = try config.parse(testing.allocator, "password = " ++ pw_hash ++ "\nimage = /k\n", null);
    defer cfg.deinit();
    // Keys typed during the pause after a wrong password are thrown away: the
    // 'm' here must not count.
    const keys = [_]Key{ .{ .char = 'm' }, .{ .char = 'x' }, .enter, .{ .char = 'm' } } ++
        @as([denied_ticks]Key, @splat(.timeout)) ++ [_]Key{.{ .char = 'm' }} ++ keysOf("password") ++ [_]Key{.enter};
    var f = FakeConsole{ .keys = &keys };
    try testing.expect(run(f.con(), &cfg, &buf, .{}).? == .manual);
    try testing.expectEqual(keys.len, f.next);
}

test "a password longer than 64 characters works" {
    const long = &@as([100]u8, @splat('k'));
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(long, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    var text: [128]u8 = undefined;
    var cfg = try config.parse(testing.allocator, try std.fmt.bufPrint(&text, "password = {s}\nimage = /k\n", .{&hex}), null);
    defer cfg.deinit();
    const keys = [_]Key{.{ .char = 'm' }} ++ keysOf(long) ++ [_]Key{.enter};
    var f = FakeConsole{ .keys = &keys };
    var buf: [256]u8 = undefined;
    try testing.expect(run(f.con(), &cfg, &buf, .{}).? == .manual);
}

test "a long menu scrolls and stays on the screen" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, "timeout = 600\nprompt\n");
    for (0..40) |i| try text.print(testing.allocator, "image = /boot/k{d}\n  label = entry-{d}.\n", .{ i, i });
    var cfg = try config.parse(testing.allocator, text.items, null);
    defer cfg.deinit();
    var buf: [256]u8 = undefined;
    // Up wraps to the last entry, which has to come into view; then open the
    // editor on it.
    var f = FakeConsole{ .keys = &.{ .up, .{ .char = 'e' }, .enter } };
    const c = run(f.con(), &cfg, &buf, .{}).?.boot;
    try testing.expectEqual(@as(usize, 39), c.index);
    try testing.expect(std.mem.indexOf(u8, f.text[0..f.text_len], "entry-39.") != null);
    try testing.expect(f.max_row < 25);
}

test "the longest possible timeout doesn't overflow" {
    var cfg = try config.parse(testing.allocator, "timeout = 4294967295\nprompt\nimage = /k\n", null);
    defer cfg.deinit();
    var buf: [256]u8 = undefined;
    var f = FakeConsole{ .keys = &.{ .timeout, .enter } };
    _ = run(f.con(), &cfg, &buf, .{}).?.boot;
    try testing.expect(std.mem.indexOf(u8, f.text[0..f.text_len], "429496730 s") != null);
}

const password_sha = "5e884898da28047151d0e56f8dc6292773603d0d6aabbdd62a11ef721d1542d8"; // "password"

test "with Secure Boot and no password, nothing can be typed" {
    var cfg = try config.parse(testing.allocator, sample, null);
    defer cfg.deinit();
    var buf: [256]u8 = undefined;
    // 'e' and 'm' are refused, each with a message that typing can't cut
    // short; Enter still boots the entry as written.
    const waited: [locked_ticks]Key = @splat(.timeout);
    const keys = [_]Key{ .{ .char = 'e' }, .enter } ++ waited ++ [_]Key{.{ .char = 'm' }} ++ waited ++ [_]Key{.enter};
    var f = FakeConsole{ .keys = &keys };
    const c = run(f.con(), &cfg, &buf, .{ .secure_boot = true }).?.boot;
    try testing.expectEqualStrings("single", c.cmdline);
    try testing.expectEqual(keys.len, f.next);
    const shown = f.text[0..f.text_len];
    try testing.expect(std.mem.indexOf(u8, shown, locked_message) != null);
    try testing.expect(std.mem.indexOf(u8, shown, "Command line") == null);
    try testing.expect(std.mem.indexOf(u8, shown, "(Secure Boot)") != null);
}

test "Setup Mode is shown and restricts nothing" {
    var cfg = try config.parse(testing.allocator, "image=/k\n label=a\n append=x\n", null);
    defer cfg.deinit();
    var f = FakeConsole{ .keys = &.{ .{ .char = 'e' }, .enter } };
    var buf: [max_cmdline]u8 = undefined;
    const c = run(f.con(), &cfg, &buf, .{ .setup_mode = true }).?.boot;
    try testing.expectEqualStrings("x", c.cmdline);
    try testing.expect(std.mem.indexOf(u8, f.text[0..f.text_len], "(Setup Mode)") != null);
}

test "with Secure Boot, the password guards editing even an unrestricted entry" {
    var cfg = try config.parse(testing.allocator, "password = " ++ password_sha ++ "\nimage = /k\nroot = /dev/x\n", null);
    defer cfg.deinit();
    var buf: [256]u8 = undefined;
    const bad = [_]Key{.{ .char = 'e' }} ++ keysOf("nope") ++ [_]Key{.enter} ++ @as([denied_ticks]Key, @splat(.timeout)) ++ [_]Key{.enter};
    var f1 = FakeConsole{ .keys = &bad };
    try testing.expectEqualStrings("root=/dev/x", run(f1.con(), &cfg, &buf, .{ .secure_boot = true }).?.boot.cmdline);
    try testing.expect(std.mem.indexOf(u8, f1.text[0..f1.text_len], "Command line") == null);

    const good = [_]Key{.{ .char = 'e' }} ++ keysOf("password") ++ [_]Key{.enter} ++ keysOf("!") ++ [_]Key{.enter};
    var f2 = FakeConsole{ .keys = &good };
    try testing.expectEqualStrings("root=/dev/x!", run(f2.con(), &cfg, &buf, .{ .secure_boot = true }).?.boot.cmdline);

    // Without Secure Boot, the same entry is edited freely.
    const free = [_]Key{.{ .char = 'e' }} ++ keysOf("?") ++ [_]Key{.enter};
    var f3 = FakeConsole{ .keys = &free };
    try testing.expectEqualStrings("root=/dev/x?", run(f3.con(), &cfg, &buf, .{}).?.boot.cmdline);
}

test "booting by hand without a menu, with and without Secure Boot" {
    var open = try config.parse(testing.allocator, "", null);
    defer open.deinit();
    var locked = try config.parse(testing.allocator, "password = " ++ password_sha ++ "\n", null);
    defer locked.deinit();

    var none = FakeConsole{ .keys = &.{} };
    // Secure Boot off: as before, with or without a configuration.
    try testing.expect(unlockWithoutMenu(none.con(), null, false));
    try testing.expect(unlockWithoutMenu(none.con(), &open, false));
    try testing.expect(unlockWithoutMenu(none.con(), &locked, false));
    // On: not without a password to ask for.
    try testing.expect(!unlockWithoutMenu(none.con(), null, true));
    try testing.expect(!unlockWithoutMenu(none.con(), &open, true));

    const good = keysOf("password") ++ [_]Key{.enter};
    var f1 = FakeConsole{ .keys = &good };
    try testing.expect(unlockWithoutMenu(f1.con(), &locked, true));
    const bad = keysOf("nope") ++ [_]Key{.enter} ++ @as([denied_ticks]Key, @splat(.timeout));
    var f2 = FakeConsole{ .keys = &bad };
    try testing.expect(!unlockWithoutMenu(f2.con(), &locked, true));
}

/// A console with a screen, to see what the editor leaves on it.
const ScreenConsole = struct {
    const rows = 6;
    const cols = 21; // the editor uses 20

    keys: []const Key,
    next: usize = 0,
    screen: [rows][cols]u8 = @splat(@splat(' ')),
    row: usize = 0,
    col: usize = 0,
    written: usize = 0,
    /// The screen and cursor as they were when the last key was asked for.
    at_row: usize = 0,
    at_col: usize = 0,

    const vt = Console.VTable{
        .clear = clear,
        .moveTo = moveTo,
        .setHighlight = setHighlight,
        .setAttr = setAttr,
        .puts = puts,
        .getKey = getKey,
        .size = size,
    };
    fn con(self: *ScreenConsole) Console {
        return .{ .ctx = self, .vtable = &vt };
    }
    fn me(ctx: *anyopaque) *ScreenConsole {
        return @ptrCast(@alignCast(ctx));
    }
    fn clear(ctx: *anyopaque) void {
        me(ctx).screen = @splat(@splat(' '));
    }
    fn moveTo(ctx: *anyopaque, row: u16, col: u16) void {
        me(ctx).row = row;
        me(ctx).col = col;
    }
    fn setHighlight(_: *anyopaque, _: bool) void {}
    fn setAttr(_: *anyopaque, _: u8) void {}
    fn puts(ctx: *anyopaque, text: []const u8) void {
        const f = me(ctx);
        for (text) |c| {
            // Off the screen, or in the column that can make it scroll.
            if (f.row >= rows or f.col >= cols - 1) @panic("wrote where the editor must not");
            f.screen[f.row][f.col] = c;
            f.col += 1;
            f.written += 1;
        }
    }
    fn getKey(ctx: *anyopaque, _: ?u32) Key {
        const f = me(ctx);
        f.at_row = f.row;
        f.at_col = f.col;
        defer f.next += 1;
        return f.keys[f.next];
    }
    fn size(_: *anyopaque) console.Size {
        return .{ .rows = rows, .cols = cols };
    }
    fn expectRow(f: *const ScreenConsole, row: usize, want: []const u8) !void {
        try testing.expectEqualStrings(want, std.mem.trimEnd(u8, &f.screen[row], " "));
    }
};

const letters = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";

test "a long line wraps onto the rows below and stays editable" {
    // 45 characters from column 4 of a 20-column editor: 16, 20 and 9.
    var buf: [100]u8 = undefined;
    @memcpy(buf[0..45], letters[0..45]);
    var len: usize = 45;
    // Up a row, delete the character before the cursor, type two.
    var f = ScreenConsole{ .keys = &.{ .up, .backspace, .{ .char = '<' }, .{ .char = '>' }, .enter } };
    try testing.expectEqual(EditResult.accepted, editLine(f.con(), 1, 4, many_rows, &buf, &len, false));
    try testing.expectEqualStrings(letters[0..24] ++ "<>" ++ letters[25..45], buf[0..len]);
    try f.expectRow(1, "    " ++ letters[0..16]);
    try f.expectRow(2, letters[16..24] ++ "<>" ++ letters[25..35]);
    try f.expectRow(3, letters[35..45]);
    try testing.expectEqual(@as(usize, 2), f.at_row);
    try testing.expectEqual(@as(usize, 10), f.at_col);
}

test "text longer than the screen scrolls by rows" {
    var buf: [200]u8 = undefined;
    var len: usize = 0;
    // Five rows are below row 1; 120 characters need seven.
    var keys: [123]Key = undefined;
    for (keys[0..120], 0..) |*k, i| k.* = .{ .char = letters[i % letters.len] };
    keys[120] = .home;
    keys[121] = .end;
    keys[122] = .enter;
    var f = ScreenConsole{ .keys = &keys };
    _ = editLine(f.con(), 1, 0, many_rows, &buf, &len, false);
    try testing.expectEqual(@as(usize, 120), len);
    // Back at the end: the last five rows, the cursor on an empty one.
    try f.expectRow(1, buf[40..60]);
    try f.expectRow(4, buf[100..120]);
    try f.expectRow(5, "");
    try testing.expectEqual(@as(usize, 5), f.at_row);
}

test "typing at the end draws one character, not the whole line" {
    var buf: [100]u8 = undefined;
    @memcpy(buf[0..50], letters[0..50]);
    var len: usize = 50;
    var f = ScreenConsole{ .keys = &.{ .{ .char = '!' }, .left, .left, .enter } };
    _ = editLine(f.con(), 0, 0, many_rows, &buf, &len, false);
    // The 50 characters once, then the typed one; moving writes nothing.
    try testing.expectEqual(@as(usize, 51), f.written);
}

test "a one-row field scrolls sideways and clears what it removes" {
    var buf: [40]u8 = undefined;
    @memcpy(buf[0..30], letters[0..30]);
    var len: usize = 30;
    var f = ScreenConsole{ .keys = &.{ .home, .delete, .end, .backspace, .enter } };
    _ = editLine(f.con(), 2, 5, 1, &buf, &len, false);
    try testing.expectEqualStrings(letters[1..29], buf[0..len]);
    // 15 cells from column 5, the last for the cursor.
    try f.expectRow(2, "     " ++ letters[15..29]);
    try f.expectRow(3, "");
}

test "a command line of the longest length can be typed" {
    var cfg = try config.parse(testing.allocator, "image = /k\n", null);
    defer cfg.deinit();
    // More than fits: what is over the limit is not taken.
    const keys = try testing.allocator.alloc(Key, max_cmdline + 12);
    defer testing.allocator.free(keys);
    @memset(keys, .{ .char = 'x' });
    keys[0] = .{ .char = 'e' };
    keys[keys.len - 1] = .enter;
    var f = FakeConsole{ .keys = keys };
    var buf: [max_cmdline]u8 = undefined;
    try testing.expectEqual(@as(usize, max_cmdline), run(f.con(), &cfg, &buf, .{}).?.boot.cmdline.len);
}
