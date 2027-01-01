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

for a in (0x1018d5c, 0x1004a1c, 0xfa6bfc, 0x10194dc, 0xfd40e0, 0xf6bdc8):
    print("%08x  %s" % (a, by_addr.get(a, "?")))

print("---- nearby symbols ----")
for a, n in sorted(by_addr.items()):
    if 0x1018c00 <= a <= 0x1018e00 or 0x10049c0 <= a <= 0x1004a80:
        print("%08x  %s" % (a, n))
