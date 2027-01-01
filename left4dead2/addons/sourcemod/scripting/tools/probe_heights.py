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
    secs.append(dict(typ=typ, addr=addr, offset=offset, size=size, link=link))

sym_by_addr = {}
for s in secs:
    if s["typ"] == 2:
        strtab = secs[s["link"]]
        for i in range(s["size"] // 16):
            nm, value, size, info, other, shndx = struct.unpack_from("<IIIBBH", data, s["offset"] + i * 16)
            if nm == 0 or value == 0:
                continue
            e = data.index(b"\x00", strtab["offset"] + nm)
            sym_by_addr.setdefault(value, data[strtab["offset"] + nm:e].decode("latin1"))

def va2off(va):
    for s in secs:
        if s["addr"] and s["addr"] <= va < s["addr"] + s["size"]:
            return s["offset"] + (va - s["addr"])
    return None

def fl(va):
    o = va2off(va)
    return struct.unpack_from("<f", data, o)[0] if o is not None else None

for va in (0xd02358, 0xc921f0, 0xbea6cc, 0xbf8b28, 0xbf8b50, 0xbeb420, 0xbf9f60):
    print("%08x  %r" % (va, fl(va)))

print("--- symbols ---")
for va in (0x9d9180, 0x8b1990, 0x41e090, 0x72bc80, 0x86ad50, 0x969080, 0x7084f0, 0x5701f0, 0x738b10, 0x50f2d0, 0x86b1d0, 0x860ea0):
    print("%08x  %s" % (va, sym_by_addr.get(va, "?")))
