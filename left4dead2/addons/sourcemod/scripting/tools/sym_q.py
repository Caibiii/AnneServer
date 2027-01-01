import struct, sys

path = r"F:\迅雷下载\server_srv.so"
data = open(path, "rb").read()

e_shoff = struct.unpack_from("<I", data, 0x20)[0]
e_shentsize = struct.unpack_from("<H", data, 0x2E)[0]
e_shnum = struct.unpack_from("<H", data, 0x30)[0]
secs = []
for i in range(e_shnum):
    off = e_shoff + i * e_shentsize
    name, typ, flags, addr, offset, size, link, info, align, entsize = struct.unpack_from("<IIIIIIIIII", data, off)
    secs.append(dict(typ=typ, addr=addr, offset=offset, size=size, link=link, name=name))

shstr = secs[struct.unpack_from("<H", data, 0x3E)[0]]["offset"]
def secname(n):
    e = data.index(b"\x00", shstr + n)
    return data[shstr + n:e].decode("latin1")

by_addr = {}
for s in secs:
    if s["typ"] == 2:
        strtab = secs[s["link"]]
        for i in range(s["size"] // 16):
            nm, value, size, info, other, shndx = struct.unpack_from("<IIIBBH", data, s["offset"] + i * 16)
            if nm == 0 or value == 0:
                continue
            e = data.index(b"\x00", strtab["offset"] + nm)
            by_addr.setdefault(value, (data[strtab["offset"] + nm:e].decode("latin1"), size, shndx))

for arg in sys.argv[1:]:
    a = int(arg, 0)
    if a in by_addr:
        n, sz, shndx = by_addr[a]
        print("%08x  %-60s size=%d sec=%s" % (a, n, sz, secname(secs[shndx]["name"]) if shndx < len(secs) else "?"))
    else:
        print("%08x  (no exact symbol) nearest:" % a)
        cands = [(k, v) for k, v in by_addr.items() if k < a and a - k < 0x400]
        cands.sort()
        for k, v in cands[-3:]:
            print("    %08x +0x%x  %s" % (k, a - k, v[0]))
