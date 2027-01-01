import struct
path = r"F:\迅雷下载\server_srv.so"
data = open(path, "rb").read()
e_shoff = struct.unpack_from("<I", data, 0x20)[0]
e_shentsize = struct.unpack_from("<H", data, 0x2E)[0]
e_shnum = struct.unpack_from("<H", data, 0x30)[0]
e_shstrndx = struct.unpack_from("<H", data, 0x32)[0]
secs = []
for i in range(e_shnum):
    off = e_shoff + i * e_shentsize
    name, typ, flags, addr, offset, size, link, info, align, entsize = struct.unpack_from("<IIIIIIIIII", data, off)
    secs.append(dict(name=name, typ=typ, addr=addr, offset=offset, size=size, link=link))

shstr = secs[e_shstrndx]
def sname(n):
    end = data.index(b"\x00", shstr["offset"] + n)
    return data[shstr["offset"] + n:end].decode("latin1")
for s in secs: s["sname"] = sname(s["name"])

syms = {}
for s in secs:
    if s["typ"] == 2:
        strtab = secs[s["link"]]
        for i in range(s["size"] // 16):
            nm, value, size, info, other, shndx = struct.unpack_from("<IIIBBH", data, s["offset"] + i * 16)
            if nm == 0: continue
            end = data.index(b"\x00", strtab["offset"] + nm)
            syms.setdefault(data[strtab["offset"] + nm:end].decode("latin1"), (value, size))

def va2off(va):
    for s in secs:
        if s["addr"] and s["addr"] <= va < s["addr"] + s["size"]:
            return s["offset"] + (va - s["addr"])

for name in ["_ZNK19ZombieBotLocomotion13GetStepHeightEv", "_ZNK16PlayerLocomotion13GetStepHeightEv"]:
    va, size = syms[name]
    off = va2off(va)
    b = data[off:off + size]
    print("%s  va=%08x size=%d" % (name, va, size))
    print("   bytes:", " ".join("%02X" % x for x in b))
    # decode fld operand
    if len(b) > 6 and b[1] == 0xD9 and b[2] == 0x05:
        const = struct.unpack_from("<I", b, 3)[0]
        coff = va2off(const)
        val = struct.unpack_from("<f", data, coff)[0] if coff else None
        print("   fld dword [%08x] = %s" % (const, val))
