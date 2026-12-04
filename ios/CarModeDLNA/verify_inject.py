import struct, sys

p = sys.argv[1]
b = open(p, "rb").read()
magic, cputype, cpusub, filetype, ncmds, sizeofcmds, flags, _ = struct.unpack("<IiiIIIII", b[:32])
print(f"magic={magic:#x} ncmds={ncmds} sizeofcmds={sizeofcmds}")
off = 32
for i in range(ncmds):
    cmd, size = struct.unpack("<II", b[off:off+8])
    if cmd in (0xC, 0x18 | 0x80000000, 0x1F, 0x20):
        name = b[off+24:off+size].rstrip(b"\0").decode("latin-1")
        print(f"  dylib cmd={cmd:#x} size={size} {name}")
    elif cmd == 0x19:
        name = b[off+8:off+24].rstrip(b"\0").decode("latin-1")
        nsects = struct.unpack("<I", b[off+64:off+68])[0]
        if name == "__TEXT":
            first_off = struct.unpack("<I", b[off+72+48:off+72+52])[0] if nsects else None
            print(f"  __TEXT first section off={first_off}")
    off += size
print("lcs end", off)
