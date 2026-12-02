# Graphics menu: design sketch

Status: the UEFI part is built (`src/common/gfx.zig`, `src/common/font8x16.zig`, `src/uefi/main.zig`; test `tests/qemu/l17-uefi-bitmap.sh`). The BIOS/VESA part is not. As built: the picture is not resolution-matched; it is scaled by a whole number and centred, and `resolution` is the only thing that changes the mode. Command-line editing and passwords use the same font, on black over the picture.

Goal: LILO's `bitmap` menu, drawn on UEFI first and on BIOS later.

## What LILO does

`bitmap = FILE` names a 640x480, 16-colour BMP. The picture is the whole
screen; the entry list is drawn over it, in a text box whose position and
colours come from the keys below. No other image formats.

| key | meaning |
|---|---|
| `bitmap = FILE` | background picture |
| `bmp-colors = fg,bg,sh[;hfg,hbg,hsh]` | text, background and shadow colour of normal and selected entries (palette indexes) |
| `bmp-table = x,y[;ncol,nrow,xsp[,spill]]` | where the entry table starts (in character cells), columns, rows, column spacing |
| `bmp-timer = x,y[;fg,bg,sh]` | where the countdown is drawn, and its colours |
| `bmp-retain` | keep the picture for the kernel (BIOS only; meaningless here, ignored) |

dklilo reads those keys already (accepted and ignored). Existing
`lilo.conf` files should keep working: same keys, same meaning.

## What it would look like

    +--------------------------------------------------+
    |  (background picture)                            |
    |                                                  |
    |     dklilo boot menu                             |
    |     > Linux 6.12            <- selected, colours |
    |       Linux 6.12 (rescue)      from bmp-colors   |
    |       Windows                                    |
    |                                                  |
    |     Booting in 4 s                  <- bmp-timer |
    +--------------------------------------------------+

Same keys as the text menu (arrows, Enter, `e`, `m`, single-key, password
prompts). Editing the command line and password entry stay in the text
console: the menu drops back to text for those (see "Open questions").

## Design

**Drawing.** UEFI: GOP `Blt` with a frame buffer. Read the BMP from the
boot volume (same path rules as `image`), decode it into a pixel array,
`Blt` it once, then draw text on top.

**Text.** The firmware text console is not usable on top of a GOP
picture. dklilo needs its own glyphs: an embedded 8x16 bitmap font
(public-domain VGA/Terminus-style, ASCII only, about 1.5 KiB for 95
glyphs), drawn cell by cell into the frame buffer. `bmp-table` and
`bmp-timer` coordinates are in 8x16 cells, as in LILO, so existing
numbers carry over.

**Structure.** A second `Console` implementation (`GfxConsole`) behind the
existing VTable: `clear`, `moveTo`, `puts`, `setAttr`, `getKey`, `size`.
`menu.zig` then needs little more than a "cell origin and grid size" so
that the table sits at `bmp-table` and the countdown at `bmp-timer`. The
border and `menu-scheme` are ignored when a bitmap is shown (the picture
and `bmp-colors` replace them).

**BMP decoding.** Only what LILO accepts: uncompressed, 4-bit (16 colour)
palette, plus 8-bit and 24-bit as a free extra. Reject RLE and anything
else with a message in `dklilo check` and fall back to the text menu.
Row order (bottom-up) and 4-byte row padding are the only fiddly parts.

**Resolution.** The picture is 640x480. A mode of exactly 640x480 is
ideal, but a TV may not offer it, and the user's TV already misbehaves at
its top mode. Rule: with `bitmap`, if `resolution` is unset, pick the
mode closest to 640x480 that is at least that size; if it is larger,
centre the picture (or integer-scale it, as an option). `resolution`
still wins when set.

**Fallbacks (must never block booting).** Missing or bad bitmap, no GOP,
or a GOP without a usable `Blt` mode: say why in the log, show the text
menu. `dklilo check` validates the file (size, format) at install time.

**Size.** A BMP decoder, the font and the blit code are roughly 5-8 KiB
of code. The loaders are at about 520-575 KiB against a 640 KiB limit, so
this fits; the font and decoder are UEFI-only at first.

## BIOS (later, separate)

Needs VESA/VBE: switch to a linear-frame-buffer mode from real mode
(int 10h, 4F02h), then draw in protected mode. The stage 2 menu runs in
32-bit mode with real-mode thunks already, so the drawing code can be the
same `GfxConsole` over a different frame buffer. Risks: VBE support on
real firmware is uneven; keyboard and serial stay as they are. Gate it
behind a working UEFI version and treat failure as "stay in text mode".

## Steps

1. BMP decoder with unit tests (4/8/24-bit, padding, bad files).
2. Font and glyph blitter; test by rendering into a byte array.
3. `GfxConsole` over a frame buffer; unit tests against an array.
4. UEFI: GOP setup, mode choice, `Blt`, hook into `menu.run`.
5. Config: `bmp-colors`, `bmp-table`, `bmp-timer` parsed and checked.
6. QEMU test: boot with a bitmap under OVMF, screenshot via the QEMU
   monitor and compare a few pixels (background colour at a known point,
   highlight colour on the selected row).
7. Docs, then the BIOS/VESA piece as its own batch.

## Open questions for the maintainer

- Text input on the graphics screen (command-line edit, passwords): draw
  it with the same font (more work, one look) or drop to the text console
  (less work, the picture disappears for those prompts)?
- Scaling for big screens: centre the 640x480 picture, or integer-scale
  it (2x at 1280x960, 3x at 1920x1440)? A TV at 1080p would show a small
  picture centred, which is the "tiny" problem again.
- Extra formats (PNG) or a higher-resolution picture of dklilo's own, as
  an extension to LILO's format?
