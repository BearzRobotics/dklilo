#!/usr/bin/env python3
"""Writes a fake NTFS boot sector that reports on COM1 which drive it was
started with (dl) and which disk a BIOS read of that drive reaches: the first
byte of the disk signature in the MBR it reads through int 13h. Used to test
`boot-as`, `master-boot` and `map-drive`.

usage: fake-drive-vbr.py out.bin
"""
import sys

def out_text(text):
    return b"".join(bytes([0xB0, ch, 0xEE]) for ch in text)  # mov al, ch ; out dx, al

code = bytes([
    0xFA,              # cli
    0x31, 0xC0,        # xor ax, ax
    0x8E, 0xD8,        # mov ds, ax
    0x8E, 0xC0,        # mov es, ax
    0x88, 0xD3,        # mov bl, dl      ; the drive we were given
    0xBA, 0xF8, 0x03,  # mov dx, 0x3F8
])
code += out_text(b"FAKE-VBR DL=")
code += bytes([0x88, 0xD8, 0xEE])              # mov al, bl ; out dx, al
code += bytes([
    0xB4, 0x02,        # mov ah, 2       ; read one sector,
    0xB0, 0x01,        # mov al, 1
    0xB9, 0x01, 0x00,  # mov cx, 1       ; cylinder 0, sector 1,
    0x30, 0xF6,        # xor dh, dh      ; head 0,
    0x88, 0xDA,        # mov dl, bl      ; of the drive we were given,
    0xBB, 0x00, 0x05,  # mov bx, 0x500   ; to 0000:0500
    0xCD, 0x13,        # int 13h
    0xBA, 0xF8, 0x03,  # mov dx, 0x3F8
])
code += out_text(b" SIG=")
code += bytes([0xA0, 0xB8, 0x06, 0xEE])        # mov al, [0x6B8] ; out dx, al
code += out_text(b"\r\n")
code += bytes([0xF4, 0xEB, 0xFD])              # hlt ; jmp back to hlt

sec = bytearray(512)
sec[0:3] = bytes([0xEB, 0x52, 0x90])           # jmp short to 0x54
sec[3:11] = b"NTFS    "
sec[0x54:0x54 + len(code)] = code
sec[510:512] = bytes([0x55, 0xAA])
open(sys.argv[1], "wb").write(sec)
