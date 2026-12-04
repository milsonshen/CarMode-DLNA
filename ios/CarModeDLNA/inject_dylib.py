#!/usr/bin/env python3
"""Inject an LC_LOAD_DYLIB into a thin arm64 Mach-O using free header padding.

Usage:
    python inject_dylib.py <binary> <install_name> [output]

The load-command area must have room between the end of the existing load
commands and the start of the first section.  Re-signing (ldid -S) is done
afterwards by the build script; this tool only rewrites the header.
"""
import struct
import sys

LC_SEGMENT_64 = 0x19
LC_LOAD_DYLIB = 0xC
LC_CODE_SIGNATURE = 0x1D
MH_MAGIC_64 = 0xFEEDFACF


def align8(n):
    return (n + 7) & ~7


def inject(data: bytes, install_name: str) -> bytes:
    if len(data) < 32:
        raise SystemExit("file too small")
    magic, cputype, cpusub, filetype, ncmds, sizeofcmds, flags, _res = struct.unpack(
        "<IiiIIIII", data[:32])
    if magic != MH_MAGIC_64:
        raise SystemExit(f"not a thin 64-bit Mach-O (magic {magic:#x})")

    off = 32
    first_section_off = None
    sig_lc_off = None
    text_fileoff = None
    for _ in range(ncmds):
        cmd, size = struct.unpack("<II", data[off:off + 8])
        if size < 8:
            raise SystemExit("corrupt load command")
        if cmd == LC_SEGMENT_64:
            name = data[off + 8:off + 24].rstrip(b"\0").decode("latin-1")
            vmaddr, vmsize, fileoff, filesize = struct.unpack(
                "<QQQQ", data[off + 24:off + 56])
            nsects = struct.unpack("<I", data[off + 64:off + 68])[0]
            if name == "__TEXT":
                text_fileoff = fileoff
                s = off + 72
                if nsects:
                    first_section_off = struct.unpack("<I", data[s + 48:s + 52])[0]
        elif cmd == LC_CODE_SIGNATURE:
            sig_lc_off = off
        off += size

    end_of_lcs = off
    if first_section_off is None:
        raise SystemExit("cannot locate first section")
    free = first_section_off - end_of_lcs
    if free <= 0:
        raise SystemExit(f"no header padding ({free} bytes free)")

    name_bytes = install_name.encode("utf-8") + b"\0"
    cmdsize = align8(24 + len(name_bytes))
    if cmdsize > free:
        raise SystemExit(f"insufficient padding: need {cmdsize}, have {free}")

    lc = struct.pack("<IIIIII", LC_LOAD_DYLIB, cmdsize, 24, 2, 0x10000, 0x10000)
    lc += name_bytes
    lc += b"\0" * (cmdsize - len(lc))

    out = bytearray(data)
    out[end_of_lcs:end_of_lcs + cmdsize] = lc
    struct.pack_into("<II", out, 16, ncmds + 1, sizeofcmds + cmdsize)
    return bytes(out), end_of_lcs, cmdsize, free


def main():
    if len(sys.argv) < 3:
        raise SystemExit(__doc__)
    src = sys.argv[1]
    install_name = sys.argv[2]
    dst = sys.argv[3] if len(sys.argv) > 3 else src
    with open(src, "rb") as f:
        data = f.read()
    patched, at, size, free = inject(data, install_name)
    with open(dst, "wb") as f:
        f.write(patched)
    print(f"[+] injected {install_name!r} at {at} ({size} bytes, {free} free before)")
    print(f"[+] wrote {dst} ({len(patched)} bytes)")


if __name__ == "__main__":
    main()
