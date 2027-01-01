import struct, sys

path = r"F:\迅雷下载\server_srv.so"
data = open(path, "rb").read()

# ELF32 header
assert data[:4] == b"\x7fELF"
e_shoff = struct.unpack_from("<I", data, 0x20)[0]
e_shentsize = struct.unpack_from("<H", data, 0x2E)[0]
e_shnum = struct.unpack_from("<H", data, 0x30)[0]
e_shstrndx = struct.unpack_from("<H", data, 0x32)[0]

secs = []
for i in range(e_shnum):
    off = e_shoff + i * e_shentsize
    name, typ, flags, addr, offset, size, link, info, align, entsize = struct.unpack_from("<IIIIIIIIII", data, off)
    secs.append(dict(name=name, typ=typ, addr=addr, offset=offset, size=size, link=link, entsize=entsize))

shstr = secs[e_shstrndx]

def sec_name(n):
    end = data.index(b"\x00", shstr["offset"] + n)
    return data[shstr["offset"] + n:end].decode("latin1")

for s in secs:
    s["sname"] = sec_name(s["name"])

syms = {}
for s in secs:
    if s["typ"] == 2:  # SYMTAB
        strtab = secs[s["link"]]
        n = s["size"] // 16
        for i in range(n):
            nm, value, size, info, other, shndx = struct.unpack_from("<IIIBBH", data, s["offset"] + i * 16)
            if nm == 0:
                continue
            end = data.index(b"\x00", strtab["offset"] + nm)
            name = data[strtab["offset"] + nm:end].decode("latin1")
            syms.setdefault(name, (value, size))

def find(sub):
    out = []
    for k, v in syms.items():
        if sub in k:
            out.append((k, v))
    return out

for pat in ["IsBlocked", "CanZombieSpawnHere"]:
    print("==", pat)
    for k, (v, sz) in sorted(find(pat), key=lambda x: x[1][0]):
        print("  %08x size=%-6d %s" % (v, sz, k))
