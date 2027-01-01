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

by_addr = {}
for s in secs:
    if s["typ"] == 2:
        strtab = secs[s["link"]]
        for i in range(s["size"] // 16):
            nm, value, size, info, other, shndx = struct.unpack_from("<IIIBBH", data, s["offset"] + i * 16)
            if nm == 0 or value == 0:
                continue
            e = data.index(b"\x00", strtab["offset"] + nm)
            by_addr.setdefault(value, data[strtab["offset"] + nm:e].decode("latin1"))

def va2off(va):
    for s in secs:
        if s["addr"] and s["addr"] <= va < s["addr"] + s["size"]:
            return s["offset"] + (va - s["addr"])
    return None

for a in (0x1018d5c, 0x1004a1c, 0x1018d40, 0x1018ce0, 0x1018da0, 0x1018c20, 0x1018c80):
    o = va2off(a)
    v = struct.unpack_from("<I", data, o)[0] if o else 0
    print("%08x -> holds %08x  %s" % (a, v, by_addr.get(v, by_addr.get(a, "?"))))

print("---- symbols 0x1004990..0x1004a80 ----")
for a, n in sorted(by_addr.items()):
    if 0x1004990 <= a <= 0x1004a80:
        print("%08x  %s" % (a, n))
