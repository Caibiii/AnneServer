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

names = {}
for s in secs:
    if s["typ"] == 2:
        strtab = secs[s["link"]]
        for i in range(s["size"] // 16):
            nm, value, size, info, other, shndx = struct.unpack_from("<IIIBBH", data, s["offset"] + i * 16)
            if nm == 0 or value == 0:
                continue
            e = data.index(b"\x00", strtab["offset"] + nm)
            names.setdefault(value, (data[strtab["offset"] + nm:e].decode("latin1"), size))

def va2off(va):
    for s in secs:
        if s["addr"] and s["addr"] <= va < s["addr"] + s["size"]:
            return s["offset"] + (va - s["addr"])
    return None

for a, (n, sz) in sorted(names.items()):
    if "AggresiveSpecials" in n or ("SpecialsShould" in n):
        o = va2off(a)
        print("%08x size=%-4d %s  bytes=%s" % (a, sz, n, data[o:o + 6].hex(" ").upper()))
