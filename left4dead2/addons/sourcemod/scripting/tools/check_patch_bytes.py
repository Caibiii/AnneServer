import struct

path = r"F:\迅雷下载\server_srv.so"
data = open(path, "rb").read()

e_shoff = struct.unpack_from("<I", data, 0x20)[0]
e_shentsize = struct.unpack_from("<H", data, 0x2E)[0]
e_shnum = struct.unpack_from("<H", data, 0x30)[0]
secs = []
for i in range(e_shnum):
    off = e_shoff + i * e_shentsize
    name, typ, flags, addr, offset, size, link, info, align, entsize = struct.unpack_from("<IIIIIIIIII", data, off)
    secs.append(dict(addr=addr, offset=offset, size=size))

def va2off(va):
    for s in secs:
        if s["addr"] and s["addr"] <= va < s["addr"] + s["size"]:
            return s["offset"] + (va - s["addr"])
    return None

FUNC = 0xa4a3e0
for off in (1133, 1774):
    va = FUNC + off
    o = va2off(va)
    print("offset %4d  va %08x  bytes %s" % (off, va, data[o:o + 6].hex(" ").upper()))
    print("      prev3 %s" % data[o - 3:o].hex(" ").upper())
    b = data[o:o + 6]
    if b[0] == 0x0F and b[1] in (0x85, 0x87):
        rel = struct.unpack("<i", b[2:6])[0]
        print("      target %08x" % (va + 6 + rel))
